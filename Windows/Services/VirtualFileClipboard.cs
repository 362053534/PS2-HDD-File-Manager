using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using ComDataObject = System.Runtime.InteropServices.ComTypes.IDataObject;
using FormsDataObject = System.Windows.Forms.IDataObject;

namespace PfsExplorerLite.Services;

internal sealed record DeferredPfsFile(string RelativePath, string RemoteDirectory, string Name, bool IsDirectory, long Size = 0);

[ComImport]
[Guid("3D8B0590-F691-11D2-8EA9-006097DF5BD4")]
[InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDataObjectAsyncCapability
{
    [PreserveSig] int SetAsyncMode([MarshalAs(UnmanagedType.Bool)] bool doOperationAsync);
    [PreserveSig] int GetAsyncMode([MarshalAs(UnmanagedType.Bool)] out bool isAsync);
    [PreserveSig] int StartOperation(IntPtr bindContext);
    [PreserveSig] int InOperation([MarshalAs(UnmanagedType.Bool)] out bool inOperation);
    [PreserveSig] int EndOperation(int result, IntPtr bindContext, uint effects);
}

/// <summary>
/// Windows Shell virtual-file clipboard source. The file list and contents are resolved only when
/// the paste target asks for them, so clicking Copy does not read from the PFS device.
/// </summary>
[ComVisible(true)]
internal sealed class VirtualFileClipboardDataObject : ComDataObject, FormsDataObject, IDataObjectAsyncCapability
{
    private const int S_OK = 0;
    private const int E_NOTIMPL = unchecked((int)0x80004001);
    private const int E_ABORT = unchecked((int)0x80004004);
    private const int DV_E_FORMATETC = unchecked((int)0x80040064);
    private const int DV_E_TYMED = unchecked((int)0x80040069);
    // HRESULT_FROM_WIN32(ERROR_CANCELLED)：用户取消，避免 E_FAIL「未指定的错误」。
    private const int HresultErrorCancelled = unchecked((int)0x800704C7);
    private const int DataSsameFormatEtc = 0x00040130;
    private const uint GmemMoveable = 0x0002;
    private const uint GmemZeroInit = 0x0040;
    private const uint FdAttributes = 0x00000004;
    private const uint FdFileSize = 0x00000040;
    private const uint FdUnicode = 0x80000000;
    private const uint FileAttributeNormal = 0x00000080;
    private const uint FileAttributeDirectory = 0x00000010;
    private const int FileDescriptorSize = 592;
    private const int FileDescriptorAnsiSize = 332;
    private const int FileNameOffset = 72;

    private readonly Func<IReadOnlyList<DeferredPfsFile>> _filesFactory;
    private readonly Func<DeferredPfsFile, Stream> _openStream;
    private readonly Action<Exception> _errorReporter;
    private readonly object _gate = new();
    private IReadOnlyList<DeferredPfsFile>? _files;
    private readonly List<WeakReference<Stream>> _streams = new();
    private bool _asyncMode = true;
    private bool _inOperation;

    private static readonly short FileGroupDescriptorFormat = unchecked((short)RegisterClipboardFormat("FileGroupDescriptorW"));
    private static readonly short FileGroupDescriptorAnsiFormat = unchecked((short)RegisterClipboardFormat("FileGroupDescriptor"));
    private static readonly short FileContentsFormat = unchecked((short)RegisterClipboardFormat("FileContents"));
    private static readonly short PreferredDropEffectFormat = unchecked((short)RegisterClipboardFormat("Preferred DropEffect"));

    public VirtualFileClipboardDataObject(Func<IReadOnlyList<DeferredPfsFile>> filesFactory,
        Func<DeferredPfsFile,Stream> openStream, Action<Exception> errorReporter)
    {
        _filesFactory=filesFactory;_openStream=openStream;_errorReporter=errorReporter;
    }

    public void GetData(ref FORMATETC format, out STGMEDIUM medium)
    {
        try
        {
            if (format.cfFormat is var descriptorFormat && (descriptorFormat == FileGroupDescriptorFormat || descriptorFormat == FileGroupDescriptorAnsiFormat))
            {
                if ((format.tymed & TYMED.TYMED_HGLOBAL) == 0)
                    throw new COMException("Clipboard target does not accept file descriptors.", DV_E_TYMED);
                medium = CreateHGlobalMedium(BuildFileGroupDescriptor(GetFiles(), descriptorFormat == FileGroupDescriptorFormat));
                return;
            }

            if (format.cfFormat == FileContentsFormat)
            {
                var files = GetFiles();
                if (format.lindex < 0 || format.lindex >= files.Count)
                    throw new COMException("Invalid virtual file index.", DV_E_FORMATETC);
                if ((format.tymed & TYMED.TYMED_ISTREAM) == 0)
                    throw new COMException("Clipboard target does not accept file streams.", DV_E_TYMED);

                var file = files[format.lindex];
                if (file.IsDirectory)
                {
                    medium = CreateStreamMedium(ManagedFileStream.Empty());
                    return;
                }

                medium = CreateStreamMedium(new ManagedFileStream(() => OpenCustomStream(file),Math.Max(file.Size,0)));
                return;
            }

            if (format.cfFormat == PreferredDropEffectFormat)
            {
                if ((format.tymed & TYMED.TYMED_HGLOBAL) == 0)
                    throw new COMException("Clipboard target does not accept drop effects.", DV_E_TYMED);
                // DROPEFFECT_COPY: tell Explorer this is a copy, never a move.
                medium = CreateHGlobalMedium(BitConverter.GetBytes(1u));
                return;
            }

            throw new COMException("Unsupported clipboard format.", DV_E_FORMATETC);
        }
        catch (COMException)
        {
            throw;
        }
        catch (Exception ex)
        {
            _errorReporter(ex);
            throw WrapClipboardFailure(ex);
        }
    }

    public void GetDataHere(ref FORMATETC format, ref STGMEDIUM medium) => throw new COMException("Not implemented.", E_NOTIMPL);

    public int QueryGetData(ref FORMATETC format)
    {
        if (format.cfFormat == FileGroupDescriptorFormat || format.cfFormat == FileGroupDescriptorAnsiFormat)
            return (format.tymed & TYMED.TYMED_HGLOBAL) != 0 ? S_OK : DV_E_TYMED;
        if (format.cfFormat == FileContentsFormat)
            return (format.tymed & TYMED.TYMED_ISTREAM) != 0 ? S_OK : DV_E_TYMED;
        if (format.cfFormat == PreferredDropEffectFormat)
            return (format.tymed & TYMED.TYMED_HGLOBAL) != 0 ? S_OK : DV_E_TYMED;
        return DV_E_FORMATETC;
    }

    public int GetCanonicalFormatEtc(ref FORMATETC formatIn, out FORMATETC formatOut)
    {
        formatOut = formatIn;
        formatOut.ptd = IntPtr.Zero;
        return DataSsameFormatEtc;
    }

    public void SetData(ref FORMATETC formatIn, ref STGMEDIUM medium, bool release) => throw new COMException("Read-only clipboard source.", E_NOTIMPL);

    public IEnumFORMATETC EnumFormatEtc(DATADIR direction)
    {
        if (direction != DATADIR.DATADIR_GET) throw new COMException("Not implemented.", E_NOTIMPL);
        return new FormatEnumerator(
        [
            new FORMATETC { cfFormat = FileGroupDescriptorFormat, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL },
            new FORMATETC { cfFormat = FileGroupDescriptorAnsiFormat, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL },
            new FORMATETC { cfFormat = FileContentsFormat, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_ISTREAM },
            new FORMATETC { cfFormat = PreferredDropEffectFormat, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL }
        ]);
    }

    public int DAdvise(ref FORMATETC format, ADVF advf, IAdviseSink adviseSink, out int connection)
    {
        connection = 0;
        return E_NOTIMPL;
    }

    public void DUnadvise(int connection) => throw new COMException("Not implemented.", E_NOTIMPL);
    public int EnumDAdvise(out IEnumSTATDATA enumAdvise)
    {
        enumAdvise = null!;
        return E_NOTIMPL;
    }

    public int SetAsyncMode(bool doOperationAsync)
    {
        _asyncMode = doOperationAsync;
        return S_OK;
    }

    public int GetAsyncMode(out bool isAsync)
    {
        isAsync = _asyncMode;
        return S_OK;
    }

    public int StartOperation(IntPtr bindContext)
    {
        _inOperation = true;
        return S_OK;
    }

    public int InOperation(out bool inOperation)
    {
        inOperation = _inOperation;
        return S_OK;
    }

    public int EndOperation(int result, IntPtr bindContext, uint effects)
    {
        _inOperation = false;
        lock(_gate) {
            foreach(var weak in _streams)if(weak.TryGetTarget(out var stream))stream.Dispose();
            _streams.Clear();
        }
        return S_OK;
    }

    object? FormsDataObject.GetData(string format, bool autoConvert)
    {
        try
        {
            if (format.Equals("FileGroupDescriptorW", StringComparison.Ordinal))
                return new MemoryStream(BuildFileGroupDescriptor(GetFiles(), true), writable: false);
            if (format.Equals("FileGroupDescriptor", StringComparison.Ordinal))
                return new MemoryStream(BuildFileGroupDescriptor(GetFiles(), false), writable: false);
            if (format.Equals("Preferred DropEffect", StringComparison.Ordinal))
                return new MemoryStream(BitConverter.GetBytes(1u), writable: false);
            if (format.Equals("FileContents", StringComparison.Ordinal))
            {
                var file = GetFiles().FirstOrDefault(item => !item.IsDirectory)
                    ?? throw new InvalidOperationException("没有可导出的 PFS 文件。");
                return new DeferredReadStream(() => OpenCustomStream(file),Math.Max(file.Size,0));
            }
            return null;
        }
        catch (Exception ex)
        {
            _errorReporter(ex);
            return null;
        }
    }

    object? FormsDataObject.GetData(string format) => ((FormsDataObject)this).GetData(format, true);
    object? FormsDataObject.GetData(Type format) => ((FormsDataObject)this).GetData(format.FullName ?? string.Empty, true);
    bool FormsDataObject.GetDataPresent(string format, bool autoConvert) => ((FormsDataObject)this).GetFormats(autoConvert).Contains(format, StringComparer.Ordinal);
    bool FormsDataObject.GetDataPresent(string format) => ((FormsDataObject)this).GetDataPresent(format, true);
    bool FormsDataObject.GetDataPresent(Type format) => ((FormsDataObject)this).GetDataPresent(format.FullName ?? string.Empty, true);
    string[] FormsDataObject.GetFormats(bool autoConvert) => ["FileGroupDescriptorW", "FileGroupDescriptor", "FileContents", "Preferred DropEffect"];
    string[] FormsDataObject.GetFormats() => ((FormsDataObject)this).GetFormats(true);
    void FormsDataObject.SetData(string format, bool autoConvert, object? data) { }
    void FormsDataObject.SetData(string format, object? data) { }
    void FormsDataObject.SetData(Type format, object? data) { }
    void FormsDataObject.SetData(object? data) { }

    private IReadOnlyList<DeferredPfsFile> GetFiles()
    {
        lock (_gate)
            return _files ??= _filesFactory();
    }

    private Stream OpenCustomStream(DeferredPfsFile file)
    {
        try
        {
            var stream=_openStream(file);
            lock(_gate) {
                _streams.RemoveAll(weak=>!weak.TryGetTarget(out _));
                _streams.Add(new WeakReference<Stream>(stream));
            }
            return stream;
        }
        catch (Exception ex)
        {
            _errorReporter(ex);
            throw WrapClipboardFailure(ex);
        }
    }

    internal static bool IsCancelException(Exception? error)
    {
        while (error is not null)
        {
            if (error is OperationCanceledException)
                return true;
            if (error is COMException com
                && (com.ErrorCode == HresultErrorCancelled || com.ErrorCode == E_ABORT))
                return true;
            if (error.Message.Contains("传输已取消", StringComparison.Ordinal))
                return true;
            if (error is AggregateException aggregate)
            {
                foreach (var inner in aggregate.InnerExceptions)
                {
                    if (IsCancelException(inner))
                        return true;
                }
                return false;
            }
            error = error.InnerException;
        }
        return false;
    }

    private static COMException WrapClipboardFailure(Exception ex)
    {
        // 用户取消用 ERROR_CANCELLED，避免 Shell/本进程把 E_FAIL 显示为「未指定的错误」。
        if (IsCancelException(ex))
            return new COMException(ex.Message, HresultErrorCancelled);
        return new COMException(ex.Message, unchecked((int)0x80004005));
    }

    internal static byte[] BuildFileGroupDescriptor(IReadOnlyList<DeferredPfsFile> files, bool unicode)
    {
        var descriptorSize = unicode ? FileDescriptorSize : FileDescriptorAnsiSize;
        var nameCapacity = unicode ? 520 : 260;
        var data = new byte[sizeof(uint) + files.Count * descriptorSize];
        BitConverter.GetBytes((uint)files.Count).CopyTo(data, 0);
        for (var index = 0; index < files.Count; index++)
        {
            var file = files[index];
            var offset = sizeof(uint) + index * descriptorSize;
            // FileGroupDescriptorW 需带 FD_UNICODE，否则部分 Shell 目标会忽略该描述符。
            var flags = FdAttributes | (unicode ? FdUnicode : 0u) | (!file.IsDirectory ? FdFileSize : 0u);
            BitConverter.GetBytes(flags).CopyTo(data, offset);
            BitConverter.GetBytes(file.IsDirectory ? FileAttributeDirectory : FileAttributeNormal).CopyTo(data, offset + 36);
            if (!file.IsDirectory)
            {
                var size = (ulong)Math.Max(file.Size, 0);
                BitConverter.GetBytes((uint)(size >> 32)).CopyTo(data, offset + 64);
                BitConverter.GetBytes((uint)size).CopyTo(data, offset + 68);
            }
            var name = file.RelativePath.Replace('/', '\\').TrimStart('\\');
            var fileName = name[..Math.Min(name.Length, 259)] + "\0";
            var nameBytes = (unicode ? Encoding.Unicode : Encoding.Default).GetBytes(fileName);
            Array.Copy(nameBytes, 0, data, offset + FileNameOffset, Math.Min(nameBytes.Length, nameCapacity));
        }
        return data;
    }

    private static STGMEDIUM CreateHGlobalMedium(byte[] data)
    {
        var handle = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)data.Length);
        if (handle == IntPtr.Zero) throw new OutOfMemoryException();
        var pointer = GlobalLock(handle);
        if (pointer == IntPtr.Zero) { GlobalFree(handle); throw new OutOfMemoryException(); }
        try { Marshal.Copy(data, 0, pointer, data.Length); }
        finally { GlobalUnlock(handle); }
        return new STGMEDIUM { tymed = TYMED.TYMED_HGLOBAL, unionmember = handle, pUnkForRelease = IntPtr.Zero };
    }

    private static STGMEDIUM CreateStreamMedium(IStream stream) => new()
    {
        tymed = TYMED.TYMED_ISTREAM,
        unionmember = Marshal.GetComInterfaceForObject(stream, typeof(IStream)),
        pUnkForRelease = IntPtr.Zero
    };

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterClipboardFormat(string format);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalLock(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalUnlock(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalFree(IntPtr handle);

}

internal static class VirtualFileClipboard
{
    private static VirtualFileClipboardDataObject? _owner;
    private static DataObject? _standardOwner;

    public static void Set(VirtualFileClipboardDataObject dataObject)
    {
        // 与单文件路径一致：走 WinForms 重试逻辑；copy:false 保留延迟渲染，粘贴前不落地文件。
        Clipboard.SetDataObject(dataObject, copy: false);
        _owner = dataObject;
        _standardOwner = null;
    }

    public static void SetOwnedDataObject(DataObject dataObject)
    {
        Clipboard.SetDataObject(dataObject, copy: false);
        _standardOwner = dataObject;
        _owner = null;
    }


}

internal sealed class DeferredReadStream : Stream
{
    private readonly Func<Stream> _factory;
    private Task<Stream>? _factoryTask;
    private Stream? _inner;
    private readonly long _length;
    public DeferredReadStream(Func<Stream> factory,long length) { _factory=factory;_length=length; }
    private Stream Inner => _inner ??= WaitForFactory();

    private Stream WaitForFactory()
    {
        var task = _factoryTask ??= Task.Run(_factory);
        // OLE 有时会在主 STA 线程读取虚拟流。同步等待期间继续派发窗口消息，
        // 让主窗体能重绘 PFS 导出进度，而不是整窗显示“未响应”。
        if (Application.MessageLoop)
        {
            while (!task.IsCompleted)
            {
                Application.DoEvents();
                Thread.Sleep(15);
            }
        }
        return task.GetAwaiter().GetResult();
    }
    public override bool CanRead => true;
    public override bool CanSeek => true;
    public override bool CanWrite => false;
    public override long Length => _length;
    public override long Position { get => _inner?.Position ?? 0; set => Seek(value,SeekOrigin.Begin); }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) => count == 0 ? 0 : Inner.Read(buffer, offset, count);
    public override long Seek(long offset, SeekOrigin origin)
    {
        var target=origin switch {SeekOrigin.Begin=>offset,SeekOrigin.Current=>Position+offset,SeekOrigin.End=>_length+offset,_=>throw new ArgumentOutOfRangeException(nameof(origin))};
        if(target==Position)return target;
        throw new NotSupportedException("流式拷贝不支持随机 Seek；未回退到磁盘缓存。");
    }
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    protected override void Dispose(bool disposing)
    {
        if (disposing) _inner?.Dispose();
        base.Dispose(disposing);
    }
}

[ComVisible(true)]
internal sealed class ManagedFileStream : IStream
{
    private readonly Stream _stream;
    private ManagedFileStream(Stream stream) => _stream = stream;
    internal ManagedFileStream(Func<Stream> factory,long length) => _stream = new DeferredReadStream(factory,length);
    ~ManagedFileStream() { try {_stream.Dispose();}catch{} }
    public static ManagedFileStream Empty() => new(new MemoryStream());

    public void Read(byte[] pv, int cb, IntPtr pcbRead)
    {
        var read = _stream.Read(pv, 0, cb);
        if (pcbRead != IntPtr.Zero) Marshal.WriteInt32(pcbRead, read);
    }
    public void Write(byte[] pv, int cb, IntPtr pcbWritten) => throw new NotSupportedException();
    public void Seek(long move, int origin, IntPtr newPosition)
    {
        var position = _stream.Seek(move, (SeekOrigin)origin);
        if (newPosition != IntPtr.Zero) Marshal.WriteInt64(newPosition, position);
    }
    public void SetSize(long libNewSize) => throw new NotSupportedException();
    public void CopyTo(IStream destination, long cb, IntPtr read, IntPtr written)
    {
        var buffer=new byte[512*1024];long totalRead=0,totalWritten=0;
        var accepted=Marshal.AllocCoTaskMem(sizeof(int));
        try {
            while(totalRead<cb) {
                var count=_stream.Read(buffer,0,(int)Math.Min(buffer.Length,cb-totalRead));
                if(count==0)break;
                totalRead+=count;Marshal.WriteInt32(accepted,0);
                destination.Write(buffer,count,accepted);
                var n=Marshal.ReadInt32(accepted);
                if(n<0 || n>count)throw new IOException("目标返回无效写入长度。");
                totalWritten+=n;
                if(n!=count)throw new IOException("目标未完整写入当前数据块，拷贝已停止。");
            }
        } finally {
            Marshal.FreeCoTaskMem(accepted);
            if(read!=IntPtr.Zero)Marshal.WriteInt64(read,totalRead);
            if(written!=IntPtr.Zero)Marshal.WriteInt64(written,totalWritten);
        }
    }
    public void Commit(int flags) { }
    public void Revert() => throw new NotSupportedException();
    public void LockRegion(long offset, long cb, int lockType) => throw new NotSupportedException();
    public void UnlockRegion(long offset, long cb, int lockType) => throw new NotSupportedException();
    public void Stat(out STATSTG stat, int statFlag) => stat = new STATSTG { type = 2, cbSize = _stream.Length };
    public void Clone(out IStream stream) { stream=null!;throw new NotSupportedException("流式拷贝不克隆整文件。"); }
}

[ComVisible(true)]
internal sealed class FormatEnumerator : IEnumFORMATETC
{
    private readonly FORMATETC[] _formats;
    private int _index;
    public FormatEnumerator(FORMATETC[] formats) => _formats = formats;
    public int Next(int count, FORMATETC[] formats, int[] fetched)
    {
        // 资源管理器常以 Next(1, &fmt, NULL) 探测；pceltFetched 为 null 时不得解引用。
        if (formats is null) return unchecked((int)0x80004003);
        if (count != 1 && fetched is null) return unchecked((int)0x80004003);

        var copied = 0;
        while (copied < count && _index < _formats.Length) formats[copied++] = _formats[_index++];
        if (fetched is { Length: > 0 }) fetched[0] = copied;
        return copied == count ? 0 : 1;
    }
    public int Skip(int count) { _index = Math.Min(_formats.Length, _index + count); return _index < _formats.Length ? 0 : 1; }
    public int Reset() { _index = 0; return 0; }
    public void Clone(out IEnumFORMATETC newEnum) => newEnum = new FormatEnumerator(_formats) { _index = _index };
}
