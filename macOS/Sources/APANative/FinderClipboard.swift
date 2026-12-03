import AppKit
import APACore
import APAVirtualFS

/// App-lifetime loopback filesystem. Only selected nodes are advertised; contents
/// flow through the storage queue, one <=1 MiB read at a time, without staging.
final class FinderClipboard {
    struct File {
        let entry: Entry
        let parent: String
        let partition: String
        let storage: Storage
        let cancel: Cancellation
    }
    private var server: OpaquePointer?
    private var mount: URL?
    private var root: URL?
    private var files = [UInt64:File]() // storage queue only
    private var nextID: UInt64 = 1
    private let queue: DispatchQueue
    private let report: (String)->Void
    private(set) var published = [URL]()
    private var bytesRead: UInt64 = 0
    private let tokenLock=NSLock()
    private var readTokens=[Cancellation]()
    func cancelReads() { tokenLock.lock(); let tokens=readTokens; tokenLock.unlock(); tokens.forEach { $0.cancel() } }
    init(queue: DispatchQueue, report: @escaping (String)->Void) { self.queue=queue; self.report=report }
    // Called on the bridge thread; never synchronously dispatch onto the UI thread.
    private func read(_ id: UInt64, offset: UInt64, count: UInt32, into buffer: UnsafeMutablePointer<UInt8>) -> Int32 {
        queue.sync {
            autoreleasepool {
                do {
                    guard let file=files[id] else { return Int32(EIO) }
                    try file.cancel.check()
                    try file.storage.mount(file.partition,file.cancel)
                    let bytes=try file.storage.readRange(file.entry,parent:file.parent,offset:offset,count:Int(count),cancel:file.cancel)
                    guard bytes.count==Int(count) else { throw APAError.message("源文件读取被截断") }
                    bytes.copyBytes(to:buffer,count:bytes.count); bytesRead += UInt64(bytes.count)
                    return 0
                } catch { report("Finder 拷贝读取失败："+error.localizedDescription); return Int32(EIO) }
            }
        }
    }
    static func cleanupStaleMounts() {
        let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("com.fengge.apa-file-manager.mac/ClipboardBridge",isDirectory:true)
        // Reclaim only our PID/UUID directories whose owner process has exited.
        // Never inspect historic content caches or unrelated network volumes.
        for old in (try? FileManager.default.contentsOfDirectory(at:base,includingPropertiesForKeys:[.isSymbolicLinkKey],options:[])) ?? [] {
            let pieces=old.lastPathComponent.split(separator:"-",maxSplits:1)
            guard pieces.count==2, let pid=Int32(pieces[0]), pid>0, UUID(uuidString:String(pieces[1])) != nil,
                  (try? old.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink)==false else { continue }
            guard Darwin.kill(pid,0) != 0, errno==ESRCH else { continue }
            let source=old.appendingPathComponent("source",isDirectory:true)
            if apa_cleanup_stale_mount(source.path)==0 { _ = Darwin.rmdir(source.path); _ = Darwin.rmdir(old.path) }
        }
    }
    private func start() throws {
        if server != nil { return }
        let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("com.fengge.apa-file-manager.mac/ClipboardBridge",isDirectory:true)
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        Self.cleanupStaleMounts()
        let root=base.appendingPathComponent("\(getpid())-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        self.root=root
        let mount=root.appendingPathComponent("source",isDirectory:true)
        try FileManager.default.createDirectory(at:mount,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let username="apa"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(12)
        let secret=UUID().uuidString+UUID().uuidString
        guard let server=apa_bridge_start(username,secret,{ opaque,id,offset,count,buffer in
            guard let opaque, let buffer else { return Int32(EIO) }
            return Unmanaged<FinderClipboard>.fromOpaque(opaque).takeUnretainedValue().read(id,offset:offset,count:count,into:buffer)
        },Unmanaged.passUnretained(self).toOpaque()) else { throw APAError.message("无法启动 Finder 只读文件桥接") }
        self.server=server
        let result=apa_mount_readonly(apa_bridge_port(server),username,secret,mount.path)
        guard result==0 else {
            // No snapshot nodes exist yet, so this server cannot be waiting
            // for a backend read on our queue. Join it before allowing retry.
            _ = apa_cleanup_stale_mount(mount.path)
            apa_bridge_stop(server); _ = Darwin.rmdir(mount.path); _ = Darwin.rmdir(root.path)
            self.server=nil; self.root=nil
            throw APAError.message("无法挂载 Finder 只读文件桥接（\(result)）")
        }
        self.mount=mount
    }
    /// Storage queue. Collect metadata only; no file content is read here.
    func prepare(_ selected: [Entry], parent: String, partition: String, storage: Storage, cancel: Cancellation) throws -> [URL] {
        struct Node { let path: String; let entry: Entry; let parent: String }
        let snapshot=UUID().uuidString
        var nodes=[Node](), seen=Set<String>(), nameBytes=0
        func collect(_ entry: Entry, _ parent: String, _ path: String, _ depth: Int) throws {
            try cancel.check(); try Names.component(entry.name)
            guard depth<128, nodes.count<60000 else { throw APAError.message("拷贝目录层级或项目数量超出限制") }
            // Native SMB maps ASCII reserved names to SFM private characters.
            // Refuse unsupported representations instead of silently renaming data.
            guard !entry.name.contains(where:{ "\\:*?\"<>|".contains($0) }), !entry.name.hasSuffix(" "), !entry.name.hasSuffix(".") else {
                throw APAError.message("Finder 按需拷贝暂不支持此名称，请先重命名或使用拖拽：\(entry.name)")
            }
            let virtual=path.precomposedStringWithCanonicalMapping
            guard seen.insert(virtual.folding(options:[.caseInsensitive],locale:Locale(identifier:"en_US_POSIX"))).inserted else {
                throw APAError.message("所选项目存在 Finder 无法区分的同名文件：\(entry.name)")
            }
            nameBytes+=virtual.utf8.count
            guard virtual.utf8.count<4000, nameBytes<8*1024*1024 else { throw APAError.message("所选项目的路径元数据过多") }
            nodes.append(Node(path:virtual,entry:entry,parent:parent))
            if entry.directory {
                for child in try storage.list(Names.path(parent,entry.name),cancel) {
                    try collect(child,Names.path(parent,entry.name),virtual+"/"+child.name,depth+1)
                }
            }
        }
        for entry in selected { try collect(entry,parent,snapshot+"/"+entry.name,0) }
        try start()
        guard let server, let mount else { throw APAError.message("Finder 文件桥接不可用") }
        let bytes=nodes.reduce(snapshot.utf8.count+1) { $0+$1.path.utf8.count+1 }
        guard apa_bridge_capacity(server,UInt32(nodes.count+1),bytes)==0 else {
            throw APAError.message("剪贴板引用元数据已达上限，请关闭后重新打开客户端。文件内容不会写入缓存。")
        }
        guard apa_bridge_add(server,snapshot,0,1,0)==0 else { throw APAError.message("剪贴板元数据已达上限") }
        // Each snapshot owns its cancellation token; later UI operations must
        // never reuse/cancel it accidentally.
        let readCancel=Cancellation()
        tokenLock.lock(); readTokens.append(readCancel); tokenLock.unlock()
        for node in nodes {
            let id=nextID; nextID+=1
            guard apa_bridge_add(server,node.path,node.entry.size,node.entry.directory ? 1:0,id)==0 else { throw APAError.message("剪贴板元数据已达上限") }
            if !node.entry.directory { files[id]=File(entry:node.entry,parent:node.parent,partition:partition,storage:storage,cancel:readCancel) }
        }
        let urls=selected.map { mount.appendingPathComponent(snapshot+"/"+$0.name.precomposedStringWithCanonicalMapping) }
        published=urls
        return urls
    }
    // Main thread. AppKit receives native NSCFURL objects from Objective-C.
    static func publish(_ urls: [URL]) throws {
        let result=apa_publish_files(urls.map(\.path) as CFArray)
        guard result==0 else { throw APAError.message("无法将文件引用放入剪贴板（\(result)）") }
    }
    static var ownsClipboard: Bool { apa_owns_clipboard() != 0 }
    static func releaseClipboard() { apa_release_clipboard() }
    static func isVirtualURL(_ url: URL) -> Bool {
        // Both our mount paths and Finder's file-reference URLs resolve here.
        url.standardizedFileURL.path.contains("/com.fengge.apa-file-manager.mac/ClipboardBridge/")
    }
    /// Storage queue, before source mutations. Old Finder handles fail explicitly.
    func revoke() {
        cancelReads()
        for file in files.values { file.cancel.cancel(); file.storage.endReadRanges() }
        files.removeAll(); apa_bridge_revoke(server)
        tokenLock.lock(); readTokens.removeAll(); tokenLock.unlock()
    }
    /// Must run off the storage queue: the bridge thread may be waiting for it.
    func stop(completion: @escaping ()->Void) {
        queue.async {
            self.revoke()
            let server=self.server, mount=self.mount, root=self.root
            self.server=nil; self.mount=nil; self.root=nil
            DispatchQueue.global(qos:.utility).async {
                if let mount { _ = apa_unmount_readonly(mount.path) }
                if let server { apa_bridge_stop(server) }
                // Empty task-owned mount directories only. Never recurse into a volume.
                if let mount { _ = Darwin.rmdir(mount.path) }
                if let root { _ = Darwin.rmdir(root.path) }
                // NSApplication may be waiting in a nested event loop inside a
                // main-queue quit action. Re-enter the run loop, not that queue.
                CFRunLoopPerformBlock(CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue,completion)
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }
    }
}
