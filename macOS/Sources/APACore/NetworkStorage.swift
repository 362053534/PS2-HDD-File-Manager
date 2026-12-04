import Foundation
import Darwin

public final class NetworkStorage: Storage {
    private var control: TCPSocket?
    private let host: String
    private let port: UInt16
    private let log: ((String)->Void)?
    private var mounted: String?
    private struct RetryUpload: Error { let underlying: Error }
    private var features: UInt32 = 0
    public init(host: String, port: UInt16 = 45061, cancel: Cancellation, log: ((String)->Void)? = nil) throws {
        self.host = host; self.port = port; self.log = log
        log?("正在建立 TCP 连接：\(host):\(port)")
        do { control = try TCPSocket.connect(host, port: port, cancel: cancel) }
        catch {
            log?("TCP 连接失败（\(host):\(port)）：\(error.localizedDescription)")
            throw error
        }
        log?("TCP 已连接，正在等待 HELLO 握手回复")
        var hello = Wire(); hello.put(UInt32(0x4E534650)); hello.put(UInt32(1))
        var reply = Wire(try rpc(1,hello.bytes,cancel))
        guard try reply.get(UInt32.self) == 0x4E534650, try reply.get(UInt32.self) == 1 else { throw APAError.message("ApaNetServer 协议不匹配") }
        features = try reply.get(); try reply.finish()
        log?("已连接 ApaNetServer（\(host):\(port)），features=0x\(String(features,radix:16))；本机数据口 TCP 45062")
    }
    public func disconnect() { control?.close(); control = nil }
    private func require(_ flags: UInt32) throws {
        guard features & flags == flags else { throw APAError.message("PS2 服务缺少所需功能，请更新 ApaNetServer.ELF") }
    }
    @discardableResult
    func rpc(_ command: UInt32, _ payload: Data = Data(), _ cancel: Cancellation?, timeout: TimeInterval = 30) throws -> Data {
        guard let c = control else { throw APAError.message("尚未连接 PS2") }
        guard payload.count <= 131072 else { throw APAError.message("控制请求过大") }
        var frame = Wire(); frame.put(command); frame.put(UInt32(payload.count)); frame.put(Int32(0))
        var data = frame.bytes; data.append(payload)
        let response: Data
        let result: Int32
        var phase = "发送请求"
        do {
            try c.write(data,cancel:cancel,timeout:timeout)
            phase = "等待响应头"
            var header = Wire(try c.read(12,cancel:cancel,timeout:timeout))
            _ = try header.get(UInt32.self)
            let length = try header.get(UInt32.self); result = try header.get()
            guard length <= 131072 else { throw APAError.message("控制响应过大") }
            phase = "读取响应内容（\(length) 字节）"
            response = try c.read(Int(length),cancel:cancel,timeout:timeout)
        } catch {
            disconnect()
            if case APAError.network(let detail) = error {
                throw APAError.network("APANet 命令 0x\(String(command,radix:16))，\(phase)：\(detail)")
            }
            throw error
        }
        if result != 0 {
            let names: [Int32:String] = [-2:"I/O 错误",-3:"不存在",-4:"已存在",-5:"目录非空",-6:"空间不足",-7:"参数或操作被拒绝",-8:"未挂载",-9:"设备忙",-10:"不支持",-13:"数据连接失败"]
            throw APAError.message("APANet 命令 \(String(command,radix:16))：\(names[result] ?? "失败")（\(result)）")
        }
        return response
    }
    public func mount(_ name: String, _ cancel: Cancellation) throws { try rpc(3,Wire.strings(name),cancel); mounted = name }
    public func unmount(_ cancel: Cancellation) throws { try rpc(4,Data(),cancel); mounted = nil }
    public func overview(_ cancel: Cancellation, progress: ((DiskOverview)->Void)? = nil) throws -> DiskOverview {
        var flags = Wire(); flags.put(UInt32(1)) // Include system PFS; filter locally without rescanning.
        var response = Wire(try rpc(0x10,flags.bytes,cancel))
        let count = try response.count(minimumEntryBytes:11)
        var entries = [Entry](), names = Set<String>()
        for _ in 0..<count {
            let name = try response.string(); try Names.component(name,maxBytes:32)
            let kind = try response.get(UInt8.self)
            _ = try response.get(UInt64.self) // Old ELF reports main extent only, not exact PFS total.
            if kind & 2 != 0 {
                guard names.insert(name).inserted else { throw APAError.message("分区列表包含重复名称") }
                entries.append(Entry(name,directory:true,details:"分区容量在打开后读取"))
            }
        }
        try response.finish()
        progress?(DiskOverview(entries:entries)) // Publish before the slower HDD free-space traversal.
        log?("已读取 \(entries.count) 个 PFS 分区，正在统计硬盘容量")
        var capacity = Wire(try rpc(0x11,Data(),cancel))
        let total = try capacity.get(UInt64.self), free = try capacity.get(UInt64.self)
        try capacity.finish()
        guard total >= 1024, free <= total else { throw APAError.message("无效 APA 容量响应") }
        return DiskOverview(entries:entries,total:total,free:free)
    }
    public func layout(_ cancel: Cancellation) throws -> Layout {
        try require(4)
        var w = Wire(try rpc(0x11,Data(),cancel)); let total = try w.get(UInt64.self)
        _ = try w.get(UInt64.self); try w.finish()
        return try Layout.read(total:total,cancel:cancel) { lba,count in
            var p = Wire(); p.put(lba); p.put(UInt32(count))
            return try self.rpc(0x40,p.bytes,cancel)
        }
    }
    public func list(_ path: String, _ cancel: Cancellation) throws -> [Entry] {
        var w = Wire(try rpc(0x20,Wire.strings(path),cancel))
        let count = try w.count(minimumEntryBytes:13)
        var entries = [Entry]()
        for _ in 0..<count {
            let name = try w.string(); try Names.component(name)
            let directory = try w.get(UInt8.self) != 0; let size = try w.get(UInt64.self); let details = try w.string()
            entries.append(Entry(name,directory:directory,size:size,details:details))
        }
        try w.finish(); return entries
    }
    public func space(_ cancel: Cancellation) throws -> Space {
        var w = Wire(try rpc(0x12,Data(),cancel))
        let total = try w.get(UInt64.self), free = try w.get(UInt64.self), zone = try w.get(UInt32.self)
        try w.finish(); guard free <= total, zone > 0 else { throw APAError.message("无效 PFS 容量响应") }
        return Space(total:total,free:free,zone:zone)
    }
    public func mutate(_ command: UInt32, _ values: [String], _ cancel: Cancellation) throws {
        if command >= 0x50 { try require(12) } else { try require(1) }
        var w = Wire(); for s in values { try w.putString(s) }; try rpc(command,w.bytes,cancel)
    }
    public func upload(_ local: URL, parent: String, overwrite: Bool, cancel: Cancellation, progress: (UInt64,UInt64)->Void) throws {
        let identity = try local.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey,.fileResourceIdentifierKey])
        for attempt in 0..<3 {
            do {
                try uploadAttempt(local,parent:parent,overwrite:overwrite,cancel:cancel,attempt:attempt,progress:progress)
                return
            } catch let retry as RetryUpload {
                log?("上传数据通道中断，准备第 \(attempt+2)/3 次尝试；将使用 PS2 确认的偏移续传")
                try cancel.check()
                let now = try local.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey,.fileResourceIdentifierKey])
                guard now.fileSize == identity.fileSize, now.contentModificationDate == identity.contentModificationDate,
                      String(describing:now.fileResourceIdentifier) == String(describing:identity.fileResourceIdentifier) else {
                    _ = try? rpc(0x32,Data(),nil,timeout:8)
                    throw APAError.message("本地文件已变化，已停止续传")
                }
                do {
                    if control != nil { log?("正在检查现有控制连接（PING）"); _ = try rpc(2,Data(),cancel) }
                    else { throw retry.underlying }
                } catch {
                    let part = mounted
                    log?("控制连接不可用，正在重新连接 \(host):\(port)：\(error.localizedDescription)")
                    let next = try NetworkStorage(host:host,port:port,cancel:cancel,log:log)
                    control = next.control; next.control = nil; features = next.features
                    if let part { try mount(part,cancel) }
                }
            }
        }
    }
    private func uploadAttempt(_ local: URL, parent: String, overwrite: Bool, cancel: Cancellation, attempt: Int, progress: (UInt64,UInt64)->Void) throws {
        try require(2); try Names.component(local.lastPathComponent)
        let file = try FileHandle(forReadingFrom:local); defer { try? file.close() }
        let total = try file.seekToEnd(); try file.seek(toOffset:0)
        let listener = try TCPSocket.listener(); defer { listener.close() }
        var data: TCPSocket?
        var began = false; var committing = false
        var sent: UInt64 = 0
        var phase = "发送 PUT_BEGIN"
        log?("开始上传“\(local.lastPathComponent)”：\(total) 字节，第 \(attempt+1)/3 次尝试")
        do {
            var w = Wire(); try w.putString(parent); try w.putString(local.lastPathComponent); w.put(total); w.put(UInt32(overwrite ? 1 : 0) | (attempt > 0 ? 2 : 0))
            let beginResponse = try rpc(0x30,w.bytes,cancel); began = true
            var offset: UInt64 = 0
            if attempt > 0 {
                var r = Wire(beginResponse); offset = try r.get(); try r.finish()
                guard offset <= total else { throw APAError.message("续传起点越界") }
                try file.seek(toOffset:offset)
            }
            sent = offset
            log?("PUT_BEGIN 已确认，续传起点 \(offset)/\(total) 字节；等待 PS2 回连 TCP 45062")
            phase = "等待 PS2 回连数据口 45062"
            data = try listener.acceptUpload(peer:host,cancel:cancel)
            log?("上传数据连接已启用 TCP 稳定性设置")
            phase = "发送文件数据"
            log?("数据通道已连接，开始发送文件数据")
            var nextReport = Date().addingTimeInterval(15)
            progress(sent,total)
            while sent < total {
                // FileHandle 的桥接数据需按块释放，避免长时间工作队列保留整批文件。
                try autoreleasepool {
                    try cancel.check()
                    guard let b = try file.read(upToCount:Int(min(512*1024,total-sent))), !b.isEmpty else { throw APAError.message("本地文件提前结束") }
                    try data!.write(b,cancel:cancel); sent += UInt64(b.count); progress(sent,total)
                    if Date() >= nextReport {
                        log?("上传“\(local.lastPathComponent)”第 \(attempt+1)/3 次：客户端已发送 \(sent)/\(total) 字节")
                        nextReport = Date().addingTimeInterval(15)
                    }
                }
            }
            _ = shutdown(data!.fd,SHUT_WR); data?.close(); data = nil
            committing = true
            phase = "等待 PUT_END 落盘及提交确认"
            log?("文件数据发送完毕，正在等待 PUT_END 落盘及提交确认")
            try rpc(0x31,Data(),cancel,timeout:120); progress(total,total)
            log?("PS2 已确认上传提交成功：“\(local.lastPathComponent)”")
        } catch {
            data?.close(reset:true)
            log?("上传“\(local.lastPathComponent)”第 \(attempt+1)/3 次失败：\(phase)；客户端已发送 \(sent)/\(total) 字节；\(error.localizedDescription)")
            if began, !committing, !cancel.isCancelled, attempt < 2, case APAError.network = error {
                throw RetryUpload(underlying:error)
            }
            if began, control != nil { _ = try? rpc(0x32,Data(),nil,timeout:8) }
            throw error
        }
    }
    /// One bounded GET transaction; no destination or staging file is created.
    public func readRange(_ entry: Entry, parent: String, offset: UInt64, count: Int, cancel: Cancellation) throws -> Data {
        try require(2); try Names.component(entry.name)
        guard !entry.directory, count >= 0, count <= 1024*1024, offset <= entry.size,
              UInt64(count) <= entry.size-offset else { throw APAError.message("读取范围越界") }
        try cancel.check()
        if count == 0 { return Data() }
        let listener = try TCPSocket.listener(); defer { listener.close() }
        var data: TCPSocket?; var began = false
        do {
            var request = Wire(); try request.putString(parent); try request.putString(entry.name)
            request.put(offset); request.put(UInt64(count))
            var reply = Wire(try rpc(0x33,request.bytes,cancel)); began = true
            let size = try reply.get(UInt64.self); try reply.finish()
            guard size == UInt64(count) else { throw APAError.message("源文件大小已变化，请重新拷贝") }
            data = try listener.accept(peer:host,cancel:cancel)
            let bytes = try data!.read(count,cancel:cancel,timeout:120)
            data?.close(); data = nil
            try rpc(0x34,Data(),cancel,timeout:120)
            return bytes
        } catch {
            data?.close(reset:true)
            if began, control != nil { _ = try? rpc(0x35,Data(),nil,timeout:8) }
            throw error
        }
    }
    public func download(_ entry: Entry, parent: String, to destination: URL, cancel: Cancellation, progress: (UInt64,UInt64)->Void) throws {
        try download(entry, parent: parent, to: destination, overwrite: true, cancel: cancel, progress: progress)
    }
    public func download(_ entry: Entry, parent: String, to destination: URL, overwrite: Bool, cancel: Cancellation, progress: (UInt64,UInt64)->Void) throws {
        try require(2); try Names.component(entry.name)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".apanet-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath:temporary.path,contents:nil) else { throw APAError.message("无法创建下载临时文件") }
        defer { try? FileManager.default.removeItem(at:temporary) }
        let file = try FileHandle(forWritingTo:temporary); defer { try? file.close() }
        let listener = try TCPSocket.listener(); defer { listener.close() }
        var data: TCPSocket?; var began = false
        do {
            var w = Wire(); try w.putString(parent); try w.putString(entry.name); w.put(UInt64(0)); w.put(UInt64(0))
            var response = Wire(try rpc(0x33,w.bytes,cancel)); began = true
            let total = try response.get(UInt64.self); try response.finish()
            guard total == entry.size else { throw APAError.message("远端文件大小已变化，请刷新后重试") }
            data = try listener.accept(peer:host,cancel:cancel)
            var received: UInt64 = 0
            while received < total {
                let b = try data!.read(Int(min(512*1024,total-received)),cancel:cancel,timeout:120)
                try file.write(contentsOf:b); received += UInt64(b.count); progress(received,total)
            }
            data?.close(); data = nil
            try rpc(0x34,Data(),cancel,timeout:120)
            try file.synchronize(); try file.close(); try cancel.check()
            guard Darwin.renameatx_np(AT_FDCWD,temporary.path,AT_FDCWD,destination.path,overwrite ? 0 : UInt32(RENAME_EXCL)) == 0 else { throw TCPSocket.failure("保存下载失败") }
            progress(total,total)
        } catch {
            data?.close(reset:true)
            if began, control != nil { _ = try? rpc(0x35,Data(),nil,timeout:8) }
            throw error
        }
    }
}
