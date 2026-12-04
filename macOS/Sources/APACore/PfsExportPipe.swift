import Foundation
import Darwin

/// Read-only pfsshell pipe. Payloads go straight to the caller's destination handle.
public enum PfsExportPipe {
    private final class DiagnosticTail {
        private let lock = NSLock()
        private var data = Data()
        func append(_ bytes: Data) { lock.lock(); defer { lock.unlock() }; data.append(bytes); if data.count > 65536 { data.removeFirst(data.count-65536) } }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding:data,as:UTF8.self) }
    }
    public static func copy(tool: URL, device: String, partition: String, path: String,
                            to destination: FileHandle, expected: UInt64, cancel: Cancellation,
                            progress: (UInt64,UInt64)->Void) throws {
        try cancel.check()
        for value in [device,partition,path] {
            guard !value.isEmpty, !value.utf8.contains(0), !value.contains("\n"), !value.contains("\r") else { throw APAError.message("流式导出路径无效") }
        }
        guard device.utf8.count < 4095, partition.utf8.count <= 32, path.utf8.count < 1023 else { throw APAError.message("流式导出路径过长") }
        let process = Process(); process.executableURL = tool
        var env = ProcessInfo.processInfo.environment; env["APA_EXPORT_STREAM_V1"] = "1"; process.environment = env
        let input = Pipe(), output = Pipe(), diagnostic = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = diagnostic
        try ChildProcessPipe.protect(input.fileHandleForWriting)
        try process.run()
        try? output.fileHandleForWriting.close(); try? diagnostic.fileHandleForWriting.close(); try? input.fileHandleForReading.close()
        let tail = DiagnosticTail(), group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos:.utility).async {
            defer { group.leave() }
            while true {
                let chunk: Data = autoreleasepool { (try? diagnostic.fileHandleForReading.read(upToCount:4096)) ?? Data() }
                if chunk.isEmpty { break }; tail.append(chunk)
            }
        }
        defer {
            try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
            try? diagnostic.fileHandleForReading.close()
        }
        let descriptor = output.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating:0,count:512*1024)
        func readChunk(_ count: Int) throws -> Data {
            while true {
                try cancel.check()
                var event = pollfd(fd:descriptor,events:Int16(POLLIN),revents:0)
                let ready = Darwin.poll(&event,1,200)
                if ready < 0 { if errno == EINTR { continue }; throw TCPSocket.failure("读取导出管道失败") }
                if ready == 0 { continue }
                let n = Darwin.read(descriptor,&buffer,min(count,buffer.count))
                if n < 0 { if errno == EINTR { continue }; throw TCPSocket.failure("读取导出管道失败") }
                return Data(buffer.prefix(n))
            }
        }
        do {
            try input.fileHandleForWriting.write(contentsOf:Data((device+"\n"+partition+"\n"+path+"\n").utf8))
            try input.fileHandleForWriting.close()
            var header = Data()
            while header.count < 16 {
                let chunk = try readChunk(16-header.count)
                guard !chunk.isEmpty else { throw APAError.message("pfsshell 流式导出响应被截断；请确认工具已更新") }
                header.append(chunk)
            }
            guard header.prefix(8) == Data("APASTR01".utf8) else { throw APAError.message("pfsshell 不支持无缓存流式导出，请更新工具") }
            var wire = Wire(header.subdata(in:8..<16)); let size = try wire.get(UInt64.self)
            guard size == expected else { throw APAError.message("源文件大小已变化，请刷新后重新拷贝") }
            var received: UInt64 = 0
            progress(0,size)
            while received < size {
                try autoreleasepool {
                    let chunk = try readChunk(Int(min(UInt64(buffer.count),size-received)))
                    guard !chunk.isEmpty else { throw APAError.message("源文件未传完：\(received)/\(size)") }
                    try destination.write(contentsOf:chunk); received += UInt64(chunk.count)
                    progress(received,size)
                }
            }
            guard try readChunk(1).isEmpty else { throw APAError.message("导出返回额外数据，已拒绝保存") }
            while process.isRunning { try cancel.check(); Thread.sleep(forTimeInterval:0.02) }
            process.waitUntilExit(); group.wait()
            guard process.terminationStatus == 0 else { throw APAError.message("pfsshell 流式导出失败："+tail.text) }
        } catch {
            // Only this dedicated read-only child is stopped. Never terminate a write session.
            if process.isRunning { Darwin.kill(process.processIdentifier,SIGKILL) }
            process.waitUntilExit(); group.wait()
            try cancel.check()
            throw APAError.message(error.localizedDescription+(tail.text.isEmpty ? "":"\n"+tail.text))
        }
    }
}
