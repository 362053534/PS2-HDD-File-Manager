import Foundation
import Darwin

/// Dedicated read-only child, fixed-size pipe buffers, one mounted file at a time.
/// All calls, including close(), belong to the storage queue.
final class PfsRangeSession {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let expected: UInt64
    init(tool: URL, device: String, partition: String, path: String, expected: UInt64, cancel: Cancellation) throws {
        self.expected = expected
        for (value,limit) in [(device,4095),(partition,32),(path,1022)] {
            guard !value.isEmpty, value.utf8.count <= limit, !value.utf8.contains(0), !value.contains("\n"), !value.contains("\r") else { throw APAError.message("按需读取路径无效") }
        }
        process.executableURL = tool
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey:"APA_EXPORT_STREAM_V1"); env.removeValue(forKey:"APA_NATIVE_SESSION")
        env["APA_READ_RANGES_V1"] = "1"; process.environment = env
        process.standardInput = input; process.standardOutput = output
        // Never accumulate driver output in RAM or a file.
        process.standardError = FileHandle.nullDevice
        try ChildProcessPipe.protect(input.fileHandleForWriting)
        try process.run()
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        do {
            try input.fileHandleForWriting.write(contentsOf:Data((device+"\n"+partition+"\n"+path+"\n").utf8))
            let header = try receive(16,cancel)
            guard header.prefix(8) == Data("APARNG01".utf8) else { throw APAError.message("pfsshell 缺少按需读取接口，请更新配套工具") }
            var wire = Wire(header.subdata(in:8..<16))
            guard try wire.get(UInt64.self) == expected else { throw APAError.message("源文件大小已变化，请刷新后重新拷贝") }
        } catch { close(); throw error }
    }
    deinit { close() }
    func close() {
        try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
        // This child is exclusively read-only. No writer is ever terminated here.
        if process.isRunning { Darwin.kill(process.processIdentifier,SIGKILL); process.waitUntilExit() }
    }
    private func receive(_ count: Int, _ cancel: Cancellation) throws -> Data {
        var result = Data(); let deadline = Date().addingTimeInterval(120)
        var buffer = [UInt8](repeating:0,count:min(max(count,1),512*1024))
        while result.count < count {
            try cancel.check()
            guard Date() < deadline else { throw APAError.message("本地按需读取超时") }
            var event = pollfd(fd:output.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
            let ready = Darwin.poll(&event,1,200)
            if ready < 0 { if errno == EINTR { continue }; throw TCPSocket.failure("读取管道失败") }
            if ready == 0 { continue }
            let n = Darwin.read(event.fd,&buffer,min(buffer.count,count-result.count))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw APAError.message("pfsshell 按需读取失败或响应被截断") }
            result.append(contentsOf:buffer.prefix(n))
        }
        return result
    }
    func read(offset: UInt64, count: Int, cancel: Cancellation) throws -> Data {
        guard count >= 0, count <= 1024*1024, offset <= expected, UInt64(count) <= expected-offset else { throw APAError.message("读取范围越界") }
        var request = Wire(); request.put(offset); request.put(UInt64(count))
        try cancel.check()
        do { try input.fileHandleForWriting.write(contentsOf:request.bytes) }
        catch { throw APAError.message("pfsshell 读取进程已退出或关闭输入，无法继续拷贝："+error.localizedDescription) }
        var header = Wire(try receive(8,cancel))
        guard try header.get(UInt64.self) == UInt64(count) else { throw APAError.message("按需读取长度不匹配") }
        return try receive(count,cancel)
    }
}
