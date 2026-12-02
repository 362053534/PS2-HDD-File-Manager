namespace PfsExplorerLite.Services;

/// <summary>One payload write on the selected destination volume; publish by rename only after success.</summary>
internal static class DirectFileWriter
{
    public static string TargetPath(string directory,string fileName)
    {
        if(string.IsNullOrWhiteSpace(fileName) || fileName is "." or ".." ||
            fileName.Any(c=>c<32 || "<>:\"/\\|?*".Contains(c)))
            throw new ArgumentException("文件名不能保存到 Windows 目标目录。",nameof(fileName));
        return Path.Combine(Path.GetFullPath(directory),fileName);
    }
    public static async Task WriteAsync(string target,Func<Stream,Task> produce,CancellationToken cancel)
    {
        cancel.ThrowIfCancellationRequested();
        target=Path.GetFullPath(target);
        var directory=Path.GetDirectoryName(target)!;
        Directory.CreateDirectory(directory);
        var temporary=Path.Combine(directory,".apa-export-"+Guid.NewGuid().ToString("N")+".part");
        try {
            await using(var file=new FileStream(temporary,FileMode.CreateNew,FileAccess.Write,FileShare.None,
                512*1024,FileOptions.Asynchronous|FileOptions.SequentialScan)) {
                await produce(file).ConfigureAwait(false);
                cancel.ThrowIfCancellationRequested();
                file.Flush(flushToDisk:true);
            }
            cancel.ThrowIfCancellationRequested();
            File.Move(temporary,target,overwrite:true);
        } finally {try {File.Delete(temporary);}catch{}}
    }
}
