using System.Buffers;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Text;

namespace PfsExplorerLite.Services;

/// <summary>Read-only pfsshell binary pipe. File payload is never staged on the host.</summary>
internal static class BinaryPfsExport
{
    public static async Task<long> CopyAsync(string executable, string device, string partition,
        string remotePath, Stream destination, long? expectedBytes, CancellationToken cancellationToken,
        Func<long,Task>? progress = null)
    {
        if (!destination.CanWrite) throw new ArgumentException("导出目标不可写。",nameof(destination));
        foreach (var value in new[]{device,partition,remotePath})
            if (string.IsNullOrEmpty(value) || value.IndexOfAny(['\0','\r','\n'])>=0)
                throw new ArgumentException("流式导出路径包含无效字符。");
        var info=new ProcessStartInfo(executable) {
            UseShellExecute=false,CreateNoWindow=true,RedirectStandardInput=true,
            RedirectStandardOutput=true,RedirectStandardError=true,StandardErrorEncoding=Encoding.UTF8
        };
        info.Environment["APA_EXPORT_STREAM_V1"]="1";
        using var process=new Process {StartInfo=info};
        if (!process.Start()) throw new IOException("无法启动 pfsshell 流式导出。");
        static void Stop(Process process) { try {if(!process.HasExited)process.Kill(entireProcessTree:true);}catch{} }
        using var registration=cancellationToken.Register(()=>Stop(process));
        var diagnostic=ReadDiagnosticAsync(process.StandardError);
        var buffer=ArrayPool<byte>.Shared.Rent(512*1024);
        try {
            await process.StandardInput.BaseStream.WriteAsync(Encoding.UTF8.GetBytes(device+"\n"+partition+"\n"+remotePath+"\n"),cancellationToken).ConfigureAwait(false);
            process.StandardInput.Close();
            var output=process.StandardOutput.BaseStream;
            var header=new byte[16];
            await output.ReadExactlyAsync(header,cancellationToken).ConfigureAwait(false);
            if (!header.AsSpan(0,8).SequenceEqual("APASTR01"u8))
                throw new InvalidOperationException("pfsshell 不支持无缓存流式导出，请更新工具；未回退到临时文件。");
            var size=BinaryPrimitives.ReadUInt64LittleEndian(header.AsSpan(8));
            if(size>long.MaxValue || expectedBytes is long expected && (ulong)expected!=size)
                throw new IOException("源文件大小已变化，请刷新后重新拷贝。");
            long received=0;
            if(progress is not null)await progress(0).ConfigureAwait(false);
            while(received<(long)size) {
                var n=await output.ReadAsync(buffer.AsMemory(0,(int)Math.Min(buffer.Length,(long)size-received)),cancellationToken).ConfigureAwait(false);
                if(n==0)throw new EndOfStreamException($"源文件未传完：{received}/{size}。");
                await destination.WriteAsync(buffer.AsMemory(0,n),cancellationToken).ConfigureAwait(false);
                received+=n;
                if(progress is not null)await progress(received).ConfigureAwait(false);
            }
            if(await output.ReadAsync(buffer.AsMemory(0,1),cancellationToken).ConfigureAwait(false)!=0)
                throw new IOException("pfsshell 导出返回了额外数据，已拒绝保存。");
            await process.WaitForExitAsync(cancellationToken).ConfigureAwait(false);
            var error=await diagnostic.ConfigureAwait(false);
            if(process.ExitCode!=0)throw new IOException("pfsshell 流式导出失败："+error);
            await destination.FlushAsync(cancellationToken).ConfigureAwait(false);
            return received;
        } catch(Exception ex) {
            Stop(process);
            try {await process.WaitForExitAsync(CancellationToken.None).ConfigureAwait(false);}catch{}
            var error=await diagnostic.ConfigureAwait(false);
            cancellationToken.ThrowIfCancellationRequested();
            if(ex is InvalidOperationException)throw;
            throw new IOException(ex.Message+(string.IsNullOrWhiteSpace(error)?"":"\n"+error),ex);
        } finally {ArrayPool<byte>.Shared.Return(buffer);}
    }
    private static async Task<string> ReadDiagnosticAsync(StreamReader reader)
    {
        var tail=new StringBuilder();var chars=new char[4096];
        while(true) {
            var n=await reader.ReadAsync(chars).ConfigureAwait(false);if(n==0)break;
            tail.Append(chars,0,n);if(tail.Length>65536)tail.Remove(0,tail.Length-65536);
        }
        return tail.ToString();
    }
}
