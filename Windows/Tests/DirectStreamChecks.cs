using System.Text;
using PfsExplorerLite.Services;

static class DirectStreamChecks
{
    public static void Run(Action<bool,string> expect)
    {
        foreach(var name in new[]{"..","../outside.iso","C:outside.iso","bad\\name.iso","alt:stream"}) {
            bool rejected=false;try{DirectFileWriter.TargetPath(Path.GetTempPath(),name);}catch(ArgumentException){rejected=true;}
            expect(rejected,"target filename stays inside selected directory: "+name);
        }
        int starts=0,cleanup=0,success=0;
        using(var never=ProducerConsumerReadStream.Start(9,(_,_)=>{Interlocked.Increment(ref starts);return Task.CompletedTask;},default,null,()=>Interlocked.Increment(ref cleanup))) {
            expect(never.Length==9 && never.Position==0 && never.Seek(0,SeekOrigin.Begin)==0,"stream metadata does not read source");
            expect(never.Read(Array.Empty<byte>(),0,0)==0 && starts==0,"zero byte read does not start source");
        }
        expect(starts==0 && cleanup==1,"never-started stream cleans up exactly once");
        using var started=new ManualResetEventSlim();int writes=0;
        var bytes=new byte[512*1024];Array.Fill(bytes,(byte)37);
        using(var stream=ProducerConsumerReadStream.Start(bytes.Length*32L,async(output,ct)=> {
            Interlocked.Increment(ref starts);started.Set();
            for(int i=0;i<32;i++) {await output.WriteAsync(bytes,ct);Interlocked.Increment(ref writes);}
        },default,()=>success++,()=>Interlocked.Increment(ref cleanup))) {
            var buffer=new byte[bytes.Length];var first=stream.Read(buffer,0,1);started.Wait();Thread.Sleep(50);
            expect(first==1 && writes<=5,"slow destination bounds queue to four 512KiB chunks plus current chunk");
            long total=first;bool intact=buffer[0]==37;
            while(true) {int n=stream.Read(buffer,0,buffer.Length);if(n==0)break;total+=n;intact &= buffer.AsSpan(0,n).IndexOfAnyExcept((byte)37)<0;}
            expect(total==32L*bytes.Length && intact && success==1,"stream bytes exact and success includes backend completion");
            expect(starts==1,"source starts once");
        }
        using var ended=new ManualResetEventSlim();
        var cancelled=ProducerConsumerReadStream.Start(100L*bytes.Length,async(output,ct)=> {
            for(int i=0;i<100;i++)await output.WriteAsync(bytes,ct);
        },default,null,()=>ended.Set());
        cancelled.Read(new byte[1],0,1);cancelled.Dispose();
        expect(ended.Wait(2000),"cancel while queue full releases blocked producer");
        foreach(var mode in new[]{"short","long","backend"}) {
            using var stream=ProducerConsumerReadStream.Start(4,async(output,ct)=> {
                await output.WriteAsync(new byte[mode=="short"?3:mode=="long"?5:4],ct);
                if(mode=="backend")throw new IOException("backend END failed");
            },default,null,null);
            bool failed=false;try {stream.CopyTo(Stream.Null);}catch(IOException){failed=true;}
            expect(failed,"stream rejects "+mode+" output");
        }
        RunTarget(expect).GetAwaiter().GetResult();
        RunBinary(expect).GetAwaiter().GetResult();
    }
    private static async Task RunTarget(Action<bool,string> expect)
    {
        var root=Path.Combine(Path.GetTempPath(),"apa-direct-target-"+Guid.NewGuid().ToString("N"));Directory.CreateDirectory(root);
        try {
            var target=Path.Combine(root,"target.iso");var original=new byte[]{7,9,11};
            foreach(var mode in new[]{"ok","fault","cancel"}) {
                await File.WriteAllBytesAsync(target,original);
                using var cts=new CancellationTokenSource();int calls=0;bool partInTarget=false,failed=false;
                try {await DirectFileWriter.WriteAsync(target,async file=> {
                    calls++;partInTarget=Directory.GetFiles(root,".apa-export-*.part").Length==1;
                    await file.WriteAsync(new byte[]{1,2,3,4});
                    expect((await File.ReadAllBytesAsync(target)).SequenceEqual(original),"old target intact during "+mode+" transfer");
                    if(mode=="fault")throw new IOException("source failure");
                    if(mode=="cancel")cts.Cancel();
                },cts.Token);}catch(IOException){failed=true;}catch(OperationCanceledException){failed=true;}
                expect(calls==1 && partInTarget && failed==(mode!="ok"),"single target write and correct completion for "+mode);
                expect((await File.ReadAllBytesAsync(target)).SequenceEqual(mode=="ok"?new byte[]{1,2,3,4}:original),"rename commit preserves target on "+mode);
                expect(Directory.GetFiles(root).Length==1,"own target part cleaned after "+mode);
            }
        } finally {Directory.Delete(root,true);}
    }
    private static async Task RunBinary(Action<bool,string> expect)
    {
        var tool=Environment.GetEnvironmentVariable("PFSSHELL_TEST_BIN");
        var image=Environment.GetEnvironmentVariable("PFSSHELL_TEST_IMAGE");
        if(tool is null || image is null) {Console.WriteLine("SKIP real binary export (set PFSSHELL_TEST_BIN and PFSSHELL_TEST_IMAGE)");return;}
        using(var data=new MemoryStream()) {
            await BinaryPfsExport.CopyAsync(tool,image,"+Direct","/游戏 空格.iso",data,1048579,default);
            var b=data.ToArray();expect(b.Length==1048579 && b.Select((v,i)=>v==(byte)(i*17)).All(x=>x),"C# real pfsshell pipe preserves NUL, 0x1A, UTF8 paths and binary bytes");
        }
        using(var data=new MemoryStream()) {
            expect(await BinaryPfsExport.CopyAsync(tool,image,"+Direct","/empty.iso",data,0,default)==0 && data.Length==0,"C# real pfsshell empty file");
        }
        foreach(var path in new[]{"/missing.iso","/"}) {
            bool failed=false;try {await BinaryPfsExport.CopyAsync(tool,image,"+Direct",path,Stream.Null,null,default);}catch(IOException){failed=true;}
            expect(failed,"C# binary export rejects missing or directory source "+path);
        }
    }
}
