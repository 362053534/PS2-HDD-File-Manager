using System.Collections.Concurrent;
using System.Runtime.ExceptionServices;

namespace PfsExplorerLite.Services;

/// <summary>Lazy, bounded sequential export; never spills file contents to disk.</summary>
internal sealed class ProducerConsumerReadStream : Stream
{
    private readonly BlockingCollection<byte[]> _queue = new(4);
    private readonly CancellationTokenSource _cancel;
    private readonly Func<Stream,CancellationToken,Task> _produce;
    private readonly Action? _success, _cleanup;
    private readonly object _gate = new();
    private readonly long _length;
    private Task? _producer;
    private Exception? _fault;
    private byte[]? _chunk;
    private int _offset, _cleaned;
    private long _position;
    private bool _disposed;

    private ProducerConsumerReadStream(long length, Func<Stream,CancellationToken,Task> produce,
        CancellationToken cancel, Action? success, Action? cleanup)
    {
        if(length<0)throw new ArgumentOutOfRangeException(nameof(length));
        _length=length;_produce=produce;_cancel=CancellationTokenSource.CreateLinkedTokenSource(cancel);
        _success=success;_cleanup=cleanup;
    }
    public static ProducerConsumerReadStream Start(long length, Func<Stream,CancellationToken,Task> produceAsync,
        CancellationToken cancellationToken, Action? onSuccess, Action? onCleanup) =>
        new(length,produceAsync,cancellationToken,onSuccess,onCleanup);
    private void EnsureStarted()
    {
        lock(_gate) {
            ObjectDisposedException.ThrowIf(_disposed,this);
            _producer ??= Task.Run(async()=> {
                try {
                    using var writer=new ChunkWriteStream(_queue,_cancel.Token,_length);
                    await _produce(writer,_cancel.Token).ConfigureAwait(false);
                    if(writer.BytesWritten!=_length)throw new EndOfStreamException("源文件未完整传输。");
                    _cancel.Token.ThrowIfCancellationRequested();
                    _success?.Invoke();
                } catch(Exception ex) {_fault=ex;}
                finally {_queue.CompleteAdding();Cleanup();}
            });
        }
    }
    private void Cleanup() {if(Interlocked.Exchange(ref _cleaned,1)==0)_cleanup?.Invoke();}
    private void Complete()
    {
        _producer!.GetAwaiter().GetResult();
        if(_fault is not null)ExceptionDispatchInfo.Capture(_fault).Throw();
        _cancel.Token.ThrowIfCancellationRequested();
    }
    public override int Read(byte[] buffer,int offset,int count)
    {
        ArgumentNullException.ThrowIfNull(buffer);
        if(offset<0 || count<0 || offset>buffer.Length-count)throw new ArgumentOutOfRangeException(nameof(count));
        lock(_gate)ObjectDisposedException.ThrowIf(_disposed,this);
        if(count==0)return 0;
        EnsureStarted();
        if(_position==_length) {Complete();return 0;}
        if(_chunk is null) {
            if(!_queue.TryTake(out _chunk,Timeout.Infinite,_cancel.Token)) {
                Complete();throw new EndOfStreamException("源文件未完整传输。");
            }
            _offset=0;
        }
        var n=Math.Min(count,_chunk.Length-_offset);
        Buffer.BlockCopy(_chunk,_offset,buffer,offset,n);
        _offset+=n;_position+=n;
        if(_offset==_chunk.Length)_chunk=null;
        // A consumer may stop after exactly Length bytes. Verify backend completion now.
        if(_position==_length)Complete();
        return n;
    }
    public override long Seek(long offset,SeekOrigin origin)
    {
        var target=origin switch {SeekOrigin.Begin=>offset,SeekOrigin.Current=>checked(_position+offset),
            SeekOrigin.End=>checked(_length+offset),_=>throw new ArgumentOutOfRangeException(nameof(origin))};
        if(target==_position)return target;
        throw new NotSupportedException("直通流只支持顺序读取，不回退到磁盘缓存。");
    }
    public override bool CanRead=>!_disposed;
    public override bool CanSeek=>!_disposed;
    public override bool CanWrite=>false;
    public override long Length=>_length;
    public override long Position {get=>_position;set=>Seek(value,SeekOrigin.Begin);}
    public override void Flush() {}
    public override void SetLength(long value)=>throw new NotSupportedException();
    public override void Write(byte[] buffer,int offset,int count)=>throw new NotSupportedException();
    protected override void Dispose(bool disposing)
    {
        if(disposing)lock(_gate) {
            if(!_disposed) {
                _disposed=true;_cancel.Cancel();_chunk=null;
                // Never wait on a producer while the consumer has stopped draining its queue.
                if(_producer is null) {Cleanup();_cancel.Dispose();}
                else _ = _producer.ContinueWith(_=> {
                    while(_queue.TryTake(out var ignored)){}
                    _cancel.Dispose();
                },TaskScheduler.Default);
            }
        }
        base.Dispose(disposing);
    }
}

internal sealed class ChunkWriteStream : Stream
{
    private const int ChunkSize=512*1024;
    private readonly BlockingCollection<byte[]> _queue;
    private readonly CancellationToken _cancel;
    private readonly long _expected;
    public long BytesWritten {get;private set;}
    public ChunkWriteStream(BlockingCollection<byte[]> queue,CancellationToken cancel,long expected)
        {_queue=queue;_cancel=cancel;_expected=expected;}
    private void Put(ReadOnlySpan<byte> buffer,CancellationToken cancel)
    {
        if(buffer.Length>_expected-BytesWritten)throw new IOException("源文件超过声明长度。");
        while(!buffer.IsEmpty) {
            cancel.ThrowIfCancellationRequested();_cancel.ThrowIfCancellationRequested();
            int n=Math.Min(buffer.Length,ChunkSize);
            _queue.Add(buffer[..n].ToArray(),cancel);BytesWritten+=n;buffer=buffer[n..];
        }
    }
    public override void Write(byte[] buffer,int offset,int count)=>Put(buffer.AsSpan(offset,count),_cancel);
    public override Task WriteAsync(byte[] buffer,int offset,int count,CancellationToken cancellationToken)
    {using var linked=CancellationTokenSource.CreateLinkedTokenSource(_cancel,cancellationToken);Put(buffer.AsSpan(offset,count),linked.Token);return Task.CompletedTask;}
    public override ValueTask WriteAsync(ReadOnlyMemory<byte> buffer,CancellationToken cancellationToken=default)
    {using var linked=CancellationTokenSource.CreateLinkedTokenSource(_cancel,cancellationToken);Put(buffer.Span,linked.Token);return ValueTask.CompletedTask;}
    public override bool CanRead=>false;
    public override bool CanSeek=>false;
    public override bool CanWrite=>true;
    public override long Length=>BytesWritten;
    public override long Position {get=>BytesWritten;set=>throw new NotSupportedException();}
    public override void Flush(){}
    public override int Read(byte[] buffer,int offset,int count)=>throw new NotSupportedException();
    public override long Seek(long offset,SeekOrigin origin)=>throw new NotSupportedException();
    public override void SetLength(long value)=>throw new NotSupportedException();
}
