import AppKit
import Combine
import UniformTypeIdentifiers
import APACore

struct SourceChoice: Equatable {
    let id: String
    let display: String
    var network: Bool { id.hasPrefix("pfsnet:") }
}
final class AppModel: ObservableObject {
    @Published var host = UserDefaults.standard.string(forKey:"PfsNetIP") ?? "192.168.100.111"
    @Published var sources = [SourceChoice]()
    @Published var sourceID: String?
    @Published var showSystem = false
    @Published var transfer = false
    @Published var cancelling = false
    @Published var speed = ""
    @Published var entries = [Entry]()
    @Published var selected = Set<String>()
    @Published var partition: String?
    @Published var path = "/"
    @Published var source = "未连接"
    @Published var status = "就绪"
    @Published var log = ""
    @Published var busy = false
    @Published var fraction: Double = 0
    @Published var capacity = "硬盘总计：—　未分配：—　当前分区：—　当前分区剩余：—"
    @Published var failure: String?
    private let queue = DispatchQueue(label:"com.fengge.apa.storage",qos:.userInitiated)
    private let finderClipboard = FinderClipboard()
    private var clipboardTokenToPublish = ""
    private var storage: Storage?
    private var backends = [String:Storage]()
    private var cachedLayout: Layout?
    private var diskTotal: UInt64?
    private var diskFree: UInt64?
    private var cachedOverview: DiskOverview?
    private var transferExpected: UInt64 = 0
    private var transferFiles = 0
    private var fileIndex = 0
    private var transferred: UInt64 = 0
    private var lastFileDone: UInt64 = 0
    private var pendingPromises = [(run: () -> Void, cancel: () -> Void)]()
    private var promising = false
    private var token = Cancellation()
    private var activity: NSObjectProtocol?
    private var progressAt = Date.distantPast
    private var started = Date()

    private func append(_ text: String) {
        log += "[\(Date().formatted(date:.omitted,time:.standard))] \(text)\n"
        if log.count > 60000 { log = String(log.suffix(50000)) }
    }
    func operation(_ title: String, transfer: Bool = false, afterSuccess: (() -> Void)? = nil, _ work: @escaping (Cancellation) throws -> Void) {
        guard !busy else { return }
        busy = true; cancelling = false; self.transfer = transfer; speed = ""; transferExpected = 0; transferFiles = 0; fileIndex = 0; transferred = 0; lastFileDone = 0; status = title; fraction = 0; token = Cancellation(); started = Date()
        let current = token
        activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"APA 文件传输或磁盘操作")
        append(title)
        queue.async {
            var errorText: String?
            do { self.backends.values.forEach { $0.endReadRanges() }; try work(current) } catch { errorText = error.localizedDescription }
            DispatchQueue.main.async {
                self.busy = false; self.transfer = false
                if let a = self.activity { ProcessInfo.processInfo.endActivity(a); self.activity = nil }
                if let text = errorText {
                    self.status = text; self.append(text)
                    if !current.isCancelled { self.failure = text }
                } else { self.status = "操作完成"; self.append("操作完成"); afterSuccess?() }
                self.nextPromise()
            }
        }
    }
    func cancel() {
        let pending = pendingPromises; pendingPromises.removeAll(); promising = false
        pending.forEach { $0.cancel() }
        cancelling = true; token.cancel(); status = "正在取消（本地写入需完成当前文件并卸载）…"
    }
    private func backend() throws -> Storage {
        guard let storage else { throw APAError.message("请先连接 PS2 或打开本地硬盘") }; return storage
    }
    private func publish(_ entries: [Entry], partition: String?, path: String, space: Space?) {
        let total = diskTotal, free = diskFree
        DispatchQueue.main.async {
            self.entries = entries.sorted { a,b in a.directory == b.directory ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.directory }
            self.partition = partition; self.path = path; self.selected = []
            self.capacity = "硬盘总计：\(total.map(Self.bytes) ?? "正在读取…")　未分配：\(free.map(Self.bytes) ?? "正在读取…")　当前分区：\(partition == nil ? "—" : space.map { Self.bytes($0.total) } ?? "—")　当前分区剩余：\(partition == nil ? "—" : space.map { Self.bytes($0.free) } ?? "—")"
        }
    }
    private func publishOverview(_ overview: DiskOverview) {
        diskTotal = overview.total; diskFree = overview.free
        DispatchQueue.main.async { self.cachedLayout = overview.validatedLayout }
        publish(overview.entries.filter { self.showSystem || !BrowserPolicy.protected($0.name) },partition:nil,path:"/",space:nil)
    }
    private func showPartitions(_ c: Cancellation, refresh: Bool = true) throws {
        let s = try backend(); try s.unmount(c)
        if !refresh, let overview = cachedOverview { publishOverview(overview); return }
        cachedOverview = nil
        let overview = try s.overview(c,progress:{ self.publishOverview($0) })
        cachedOverview = overview
        publishOverview(overview)
    }
    private func showDirectory(_ part: String, _ path: String, _ c: Cancellation) throws {
        let s = try backend(); try s.mount(part,c)
        let entries = try s.list(path,c); let space = try s.space(c)
        publish(entries,partition:part,path:path,space:space)
    }
    var hasSource: Bool { sourceID != nil }
    var networkConnected: Bool { sources.contains { $0.network } }
    var displayPath: String { partition.map { $0+":"+path } ?? "PFS 分区（双击查看）" }
    private var tool: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/tools/pfsshell") }
    private func activate(_ choice: SourceChoice, storage next: Storage, _ c: Cancellation) throws {
        try c.check()
        do { try storage?.unmount(c) }
        catch {
            try c.check()
            DispatchQueue.main.async { self.append("原来源卸载失败，切换来源后请重新连接：\(error.localizedDescription)") }
        }
        finderClipboard.revoke()
        storage = next; backends[choice.id] = next; cachedOverview = nil
        DispatchQueue.main.async {
            if !self.sources.contains(where: { $0.id == choice.id }) { self.sources.append(choice) }
            self.sourceID = choice.id; self.source = choice.display; self.cachedLayout = nil
            self.entries = []; self.selected = []; self.partition = nil; self.path = "/"
            self.capacity = "硬盘总计：—　未分配：—　当前分区：—　当前分区剩余：—"
        }
        try showPartitions(c)
    }
    func selectSource(_ id: String) {
        guard !busy, id != sourceID, let choice = sources.first(where: { $0.id == id }) else { return }
        operation("正在读取分区表…") { c in
            guard let next = self.backends[id] else { throw APAError.message("来源已断开，请刷新后重试") }
            try self.activate(choice,storage:next,c)
        }
    }
    func connect(port: UInt16 = 45061) {
        guard !busy else { return }
        let ip = host.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !ip.isEmpty else { failure = "请先填写 PS2 IP。"; return }
        UserDefaults.standard.set(ip,forKey:"PfsNetIP")
        operation("正在连接 ApaNetServer…") { c in
            let oldIDs = self.backends.keys.filter { $0.hasPrefix("pfsnet:") }
            for id in oldIDs {
                if let old = self.backends.removeValue(forKey:id) { if self.storage === old { self.storage = nil }; old.disconnect() }
            }
            DispatchQueue.main.async {
                self.sources.removeAll { $0.network }
                if self.sourceID?.hasPrefix("pfsnet:") == true { self.sourceID = nil; self.source = "未连接"; self.entries = []; self.selected = []; self.partition = nil; self.capacity = "硬盘总计：—　未分配：—　当前分区：—　当前分区剩余：—" }
            }
            let next = try NetworkStorage(host:ip,port:port,cancel:c) { [weak self] message in
                DispatchQueue.main.async { self?.append(message) }
            }
            try self.activate(SourceChoice(id:"pfsnet:"+ip,display:"PS2 ApaNetServer · \(ip)"),storage:next,c)
        }
    }
    func open(_ url: URL) {
        operation("正在读取分区表…") { c in
            let next = try LocalStorage(device:url,tool:self.tool)
            try self.activate(SourceChoice(id:url.path,display:(url.path.hasPrefix("/dev/") ? "硬盘 · " : "镜像 · ")+url.path),storage:next,c)
        }
    }
    func chooseImage() {
        guard !busy else { return }
        let p = NSOpenPanel(); p.canChooseDirectories = false; p.allowsMultipleSelection = false
        p.title = "选择 PS2 HDD 原始镜像"; p.allowedContentTypes = ["img","bin","raw"].compactMap { UTType(filenameExtension:$0) }; p.allowsOtherFileTypes = true
        if p.runModal() == .OK, let url = p.url { open(url) }
    }
    func scanDisks() {
        let previous = sourceID, remaining = sources.filter { !$0.id.hasPrefix("/dev/") }
        operation("正在扫描 PS2 APA 硬盘…") { c in
            var found = [SourceChoice]()
            for (path,display) in try NativeProcess.disks() {
                try c.check()
                do {
                    let local = try LocalStorage(device:URL(fileURLWithPath:path),tool:self.tool)
                    self.backends[path] = local; found.append(SourceChoice(id:path,display:display))
                } catch {
                    DispatchQueue.main.async { self.append("跳过 \(path)：\(error.localizedDescription)") }
                }
            }
            let choices = found
            DispatchQueue.main.async {
                self.sources.removeAll { $0.id.hasPrefix("/dev/") }; self.sources.insert(contentsOf:choices,at:0)
                self.append(choices.isEmpty ? "未检测到 PS2 APA 硬盘。" : "发现 \(choices.count) 个 PS2 APA 硬盘。")
            }
            if let choice = choices.first, let next = self.backends[choice.id] { try self.activate(choice,storage:next,c) }
            else if let previous, previous.hasPrefix("/dev/") {
                self.storage = nil
                if let choice = remaining.first, let next = self.backends[choice.id] { try self.activate(choice,storage:next,c) }
                else { DispatchQueue.main.async { self.sourceID = nil; self.entries = []; self.selected = []; self.partition = nil; self.capacity = "硬盘总计：—　未分配：—　当前分区：—　当前分区剩余：—" } }
            }
        }
    }
    func disconnect() {
        guard !busy, let choice = sources.first(where: { $0.network }) else { return }
        removeSource(choice)
    }
    private func removeSource(_ choice: SourceChoice, eject: Bool = false) {
        let active = choice.id == sourceID
        let nextChoice = sources.first { $0.id != choice.id }
        operation(eject ? "正在安全弹出硬盘…" : "正在移除来源…") { c in
            self.finderClipboard.revoke()
            if let removed = self.backends[choice.id] { try removed.unmount(c); removed.disconnect() }
            if eject { _ = try NativeProcess.run(URL(fileURLWithPath:"/usr/sbin/diskutil"),["eject",choice.id]) }
            self.backends.removeValue(forKey:choice.id)
            DispatchQueue.main.async { self.sources.removeAll { $0.id == choice.id } }
            if active {
                self.storage = nil
                if let nextChoice, let next = self.backends[nextChoice.id] { try self.activate(nextChoice,storage:next,c) }
                else {
                    DispatchQueue.main.async {
                        self.sourceID = nil; self.source = "未连接"; self.entries = []; self.selected = []; self.partition = nil; self.path = "/"
                        self.capacity = "硬盘总计：—　未分配：—　当前分区：—　当前分区剩余：—"
                    }
                }
            }
        }
    }
    func eject() {
        guard !busy, let choice = sources.first(where: { $0.id == sourceID }) else { return }
        if choice.network {
            if confirm("安全弹出硬盘", "当前来源是 ApaNetServer连接，无法硬件弹出。是否断开 ApaNetServer？") { removeSource(choice) }
        } else if choice.id.hasPrefix("/dev/") {
            if confirm("安全弹出硬盘", "确定要安全弹出吗？\n\n\(choice.display)\n\n弹出前请确认没有其它程序正在访问该硬盘。") { removeSource(choice,eject:true) }
        } else if confirm("移除镜像", "“\(choice.display)”是镜像文件，无法执行硬件弹出。是否仅从列表中移除？") { removeSource(choice) }
    }
    func setShowSystem(_ value: Bool) {
        guard !busy else { return }
        if value && !confirm("显示系统分区", "即将显示系统保留分区（如 __system、__common 等）。\n\n确认后可以浏览并自由读写这些分区内的文件，但禁止删除或重命名系统分区本身。\n误操作可能导致 PS2 无法正常启动。\n\n是否继续？") { return }
        showSystem = value
        if hasSource && partition == nil { operation("更新分区显示") { c in try self.showPartitions(c,refresh:false) } }
    }
    func refresh() {
        guard hasSource, !busy else { return }
        let p = partition, folder = path
        operation("刷新") { c in
            if let p { try self.showDirectory(p,folder,c) } else { try self.showPartitions(c) }
        }
    }
    func navigate(_ e: Entry) {
        guard e.directory else { return }
        let p = partition, folder = path
        operation("打开 \(e.name)") { c in
            if let p { try self.showDirectory(p,Names.path(folder,e.name),c) }
            else { try self.showDirectory(e.name,"/",c) }
        }
    }
    func openSelected() { if selected.count == 1, let e = entries.first(where:{ selected.contains($0.name) }) { navigate(e) } }
    func up() {
        guard let p = partition else { return }
        let current = path
        operation("返回上级") { c in
            if current == "/" { try self.showPartitions(c,refresh:false) }
            else { let parent = (current as NSString).deletingLastPathComponent; try self.showDirectory(p,parent.isEmpty ? "/" : parent,c) }
        }
    }
    func prompt(_ title: String, initial: String = "") -> String? {
        let alert = NSAlert(); alert.messageText = title
        let field = NSTextField(string:initial); field.frame = NSRect(x:0,y:0,width:360,height:26)
        alert.accessoryView = field; alert.addButton(withTitle:"确定"); alert.addButton(withTitle:"取消")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    func confirm(_ title: String, _ message: String) -> Bool {
        let alert = NSAlert(); alert.alertStyle = .warning; alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle:"继续"); alert.addButton(withTitle:"取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
    func createDirectory() {
        guard !busy else { return }
        guard let p = partition, let name = prompt("新建目录") else { return }
        let folder = path
        operation("新建目录 \(name)") { c in
            try Names.component(name); let s = try self.backend(); try s.mount(p,c)
            self.finderClipboard.revoke(); try s.mutate(0x21,[folder,name],c); try self.showDirectory(p,folder,c)
        }
    }
    func rename() {
        guard !busy, selected.count == 1, let name = selected.first,
              partition != nil || !BrowserPolicy.protected(name),
              let newName = prompt(partition == nil ? "重命名分区" : "重命名",initial:name) else { return }
        rename(name,to:newName)
    }
    func rename(_ name: String, to newName: String) {
        guard !busy, newName != name, partition != nil || (!BrowserPolicy.protected(name) && !BrowserPolicy.protected(newName)) else { return }
        let p = partition, folder = path
        operation("正在重命名…") { c in
            try Names.component(newName); let s = try self.backend()
            if let p { try s.mount(p,c); self.finderClipboard.revoke(); try s.mutate(0x24,[folder,name,newName],c); try self.showDirectory(p,folder,c) }
            else { self.cachedOverview = nil; self.finderClipboard.revoke(); try PartitionOperations.apply(0x52,values:[name,newName],storage:s,cancel:c); try self.showPartitions(c) }
        }
    }
    func createPartition() {
        guard !busy, hasSource, partition == nil else { return }
        // Overview caches are display-only. Fetch a fresh validated layout even
        // before presenting the size form; apply() independently rechecks it.
        operation("正在校验创建分区所需的完整布局…",afterSuccess:{ self.presentCreatePartition() }) { c in
            let layout = try self.backend().layout(c)
            self.diskTotal = layout.total; self.diskFree = layout.free
            DispatchQueue.main.async { self.cachedLayout = layout }
        }
    }
    private func presentCreatePartition() {
        guard !busy, hasSource, partition == nil else { return }
        guard let layout = cachedLayout else { failure = "请先刷新分区表。"; return }
        let maximum: UInt64
        do { maximum = try ApaAllocation.maximum(layout) } catch { failure = error.localizedDescription; return }
        guard maximum > 0 else { failure = "当前布局没有可完整创建 PFS 分区的空间。"; return }
        guard let (name,size) = NativeDialogs.createPartition(free:layout.free,maximum:maximum) else { return }
        do {
            try Names.partition(name)
            guard !layout.partitions.contains(where: { $0.isMain && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw APAError.message("分区“\(name)”已存在，已取消创建。")
            }
            guard !BrowserPolicy.protected(name) else { throw APAError.message("不能使用系统保留分区名") }
            let bytes = try Names.size(size)
            guard bytes <= layout.free else { throw APAError.message("APA 未分配空间不足。未执行任何写入。") }
            try ApaAllocation.requireComplete(layout,bytes:bytes)
            guard NativeDialogs.confirmPartition(source:source,name:name,bytes:bytes) else { return }
        } catch { failure = error.localizedDescription; return }
        operation("创建分区 \(name)") { c in
            self.cachedOverview = nil
            self.finderClipboard.revoke(); try PartitionOperations.apply(0x50,values:[name,size],storage:self.backend(),cancel:c); try self.showPartitions(c)
        }
    }
    func deleteSelected() {
        let items = entries.filter { selected.contains($0.name) }, p = partition, folder = path
        guard !busy, !items.isEmpty, p != nil || (items.count == 1 && !BrowserPolicy.protected(items[0].name)) else { return }
        if p == nil {
            guard confirm("第一次确认：删除 PFS 分区", "将永久删除 PFS 分区“\(items[0].name)”（\(items[0].size > 0 ? Self.bytes(items[0].size) : "容量以完整布局校验为准")）及其全部文件。\n\n来源：\(source)\n\n此操作会修改 APA 分区表，删除后无法恢复。确定继续？"),
                  confirm("第二次确认：永久删除", "最后确认：立即删除“\(items[0].name)”？\n\n程序将在删除后重新校验 APA 分区表。") else { return }
        } else if !confirm("删除", "确定要删除选中的 \(items.count) 个项目吗？\n"+items.map(\.name).joined(separator:"\n")+"\n目录将递归删除，此操作无法撤销。") { return }
        operation("删除所选项目") { c in
            let s = try self.backend()
            if let p {
                try s.mount(p,c)
                for e in items { try self.delete(e,parent:folder,storage:s,cancel:c,depth:0) }
                try self.showDirectory(p,folder,c)
            } else {
                self.cachedOverview = nil
                for e in items { self.finderClipboard.revoke(); try PartitionOperations.apply(0x51,values:[e.name],storage:s,cancel:c) }
                try self.showPartitions(c)
            }
        }
    }
    private func delete(_ e: Entry, parent: String, storage: Storage, cancel: Cancellation, depth: Int) throws {
        try cancel.check(); guard depth < 128 else { throw APAError.message("目录嵌套过深") }
        if e.directory {
            let folder = try Names.path(parent,e.name)
            for child in try storage.list(folder,cancel) { try delete(child,parent:folder,storage:storage,cancel:cancel,depth:depth+1) }
        }
        finderClipboard.revoke()
        try storage.mutate(e.directory ? 0x22:0x23,[parent,e.name],cancel)
    }
    static func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount:Int64(clamping:n),countStyle:.binary) }
    private func progress(_ name: String, _ done: UInt64, _ total: UInt64) {
        transferred += done >= lastFileDone ? done-lastFileDone : done; lastFileDone = done
        guard Date().timeIntervalSince(progressAt) > 0.15 || done == total else { return }
        progressAt = Date()
        let rate = Double(transferred)/max(0.001,Date().timeIntervalSince(started))
        let elapsed = Int(Date().timeIntervalSince(started))
        let fraction = transferExpected > 0 ? min(1,Double(transferred)/Double(transferExpected)) : (total == 0 ? 1 : Double(done)/Double(total))
        let index = fileIndex, count = max(1,transferFiles)
        DispatchQueue.main.async {
            self.speed = "\(Self.bytes(UInt64(rate)))/s · \(elapsed/60):\(String(format:"%02d",elapsed%60))"
            self.fraction = fraction
            self.status = "[\(index)/\(count)] \(name) · \(Self.bytes(done)) / \(Self.bytes(total))"
        }
    }
    static func clipboardURLs() -> [URL] {
        let urls = NSPasteboard.general.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
        return urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath:$0.path) }
    }
    func paste() {
        guard !FinderClipboard.ownsClipboard else { failure="请在 Finder 选中目标文件夹，使用“服务 → 粘贴 PFS 文件”。"; return }
        copyLocalItemsToPfs(Self.clipboardURLs())
    }
    func copyLocalItemsToPfs(_ urls: [URL]) {
        guard !busy, !urls.isEmpty else { return }
        guard let part = partition else { failure = "请先双击打开一个 PFS 分区，再拖入文件。"; return }
        let folder = path
        operation("正在扫描拷贝冲突…",transfer:true) { c in
            let s = try self.backend(); try s.mount(part,c)
            var plan = [(url:URL,parent:String,directory:Bool,size:UInt64,existing:Entry?)]()
            var cache = [String:[Entry]](), freshFolders = Set<String>()
            func scan(_ url: URL, _ parent: String, _ depth: Int) throws {
                try c.check(); guard depth < 128 else { throw APAError.message("目录嵌套过深") }
                let v = try url.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey,.isRegularFileKey,.fileSizeKey])
                guard v.isSymbolicLink != true else { throw APAError.message("不拷贝符号链接：\(url.lastPathComponent)") }
                try Names.component(url.lastPathComponent)
                let directory = v.isDirectory == true
                guard directory || v.isRegularFile == true else { throw APAError.message("仅支持普通文件和目录") }
                if cache[parent] == nil { cache[parent] = freshFolders.contains(parent) ? [] : try s.list(parent,c) }
                let existing = cache[parent]!.first { $0.name == url.lastPathComponent }
                plan.append((url,parent,directory,UInt64(v.fileSize ?? 0),existing))
                cache[parent]!.removeAll { $0.name == url.lastPathComponent }
                cache[parent]!.append(Entry(url.lastPathComponent,directory:directory,size:UInt64(v.fileSize ?? 0)))
                if directory {
                    let remote = try Names.path(parent,url.lastPathComponent)
                    if existing?.directory != true { freshFolders.insert(remote) }
                    for child in try FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil).sorted(by: { $0.path < $1.path }) { try scan(child,remote,depth+1) }
                }
            }
            for url in urls { try scan(url,folder,0) }
            var overwrite = false
            if plan.contains(where: { $0.existing != nil }) {
                DispatchQueue.main.sync {
                    let alert = NSAlert(); alert.messageText = "发现同名项目"
                    alert.informativeText = "目标 PFS 目录中发现同名文件或目录。\n选择“全部覆盖”将替换同名文件，并合并同名目录。"
                    alert.addButton(withTitle:"全部覆盖"); alert.addButton(withTitle:"取消")
                    overwrite = alert.runModal() == .alertFirstButtonReturn
                }
                if !overwrite { c.cancel(); throw APAError.cancelled }
            }
            try c.check()
            let space = try s.space(c)
            let zone = max(UInt64(1),UInt64(space.zone))
            var needed: UInt64 = 0
            for item in plan {
                let required = item.directory ? (item.existing?.directory == true ? 0:zone) : ((item.size+zone-1)/zone)*zone
                let old = item.existing.map { $0.directory ? 0 : (($0.size+zone-1)/zone)*zone } ?? 0
                let net = s is LocalStorage ? required : (required > old ? required-old:0)
                let (next,overflow) = needed.addingReportingOverflow(net)
                guard !overflow else { throw APAError.message("拷贝大小超出支持范围") }; needed = next
            }
            guard needed <= space.free else { throw APAError.message("PFS 分区剩余空间不足：需要 \(Self.bytes(needed))，当前可用 \(Self.bytes(space.free))。未执行任何写入。") }
            self.transferExpected = plan.filter { !$0.directory }.reduce(0) { $0+$1.size }
            self.transferFiles = plan.filter { !$0.directory }.count
            DispatchQueue.main.async { self.append("PFS 拷贝空间预检通过：当前分区剩余 \(Self.bytes(space.free))，预计净占用 \(Self.bytes(needed))。"); self.status = "正在拷贝 \(plan.count) 个项目…" }
            let performImport = {
                for item in plan {
                    try c.check()
                    let existing = try s.list(item.parent,c).first { $0.name == item.url.lastPathComponent }
                    if let existing, existing.directory != item.directory {
                        guard overwrite else { throw APAError.message("目标已变化，请重新拷贝") }
                        try self.delete(existing,parent:item.parent,storage:s,cancel:c,depth:0)
                    }
                    if item.directory {
                        if existing?.directory != true { self.finderClipboard.revoke(); try s.mutate(0x21,[item.parent,item.url.lastPathComponent],c) }
                    } else {
                        guard existing == nil || overwrite else { throw APAError.message("目标已存在：\(item.url.lastPathComponent)") }
                        self.lastFileDone = 0; self.fileIndex += 1
                        try s.upload(item.url,parent:item.parent,overwrite:overwrite,cancel:c) { self.progress(item.url.lastPathComponent,$0,$1) }
                        DispatchQueue.main.async { self.append("已拷贝 \(item.url.lastPathComponent)（\(Self.bytes(item.size))）") }
                    }
                }
            }
            self.finderClipboard.revoke()
            if let local = s as? LocalStorage { try local.withImportSession(c,performImport) }
            else { try performImport() }
            try self.showDirectory(part,folder,c)
        }
    }
    func copySelected() {
        let items = entries.filter { selected.contains($0.name) }
        guard let part = partition, !items.isEmpty else { return }
        let folder = path
        operation("正在准备拷贝文件引用…",afterSuccess:{
            do {
                try FinderClipboard.publish(self.clipboardTokenToPublish)
                self.status="已记录拷贝选择。在 Finder 选中目标文件夹，右键“服务 → 粘贴 PFS 文件”；保持客户端及来源连接。"
                self.append(self.status)
            } catch { self.failure=error.localizedDescription; self.append(error.localizedDescription) }
        }) { c in
            let storage=try self.backend(); try storage.mount(part,c)
            self.clipboardTokenToPublish=try self.finderClipboard.prepare(items,parent:folder,partition:part,storage:storage,cancel:c)
        }
    }
    /// Native Finder Service: target is delivered by AppKit, not a URL handler,
    /// shell command, mounted share or network listener. Selection stays in memory.
    func pasteToFinder(_ targets: [URL]) throws {
        guard !busy else { throw APAError.message("客户端正在操作，请完成或取消后再粘贴。") }
        guard targets.count == 1, let destination = targets.first, destination.isFileURL else {
            throw APAError.message("请在 Finder 中仅选中一个目标文件夹，再使用“粘贴 PFS 文件”。")
        }
        let values = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw APAError.message("粘贴目标必须是普通文件夹，不能是文件或符号链接。")
        }
        guard let token = NSPasteboard.general.string(forType: FinderClipboard.type) else {
            throw APAError.message("请先在 PFS 浏览器中选择项目并按 Cmd+C。")
        }
        // Fail before queuing, and recheck on the queue after any source mutation.
        _ = try finderClipboard.snapshot(for: token)
        operation("正在向 Finder 目标拷贝…", transfer: true) { c in
            let snapshot = try self.finderClipboard.snapshot(for: token)
            let s = snapshot.storage
            try s.mount(snapshot.partition, c)
            let live = try s.list(snapshot.parent, c)
            for entry in snapshot.entries {
                guard live.contains(entry) else { throw APAError.message("来源已变化，请刷新后重新拷贝：\(entry.name)") }
                // Reject conflicts before writing any selected top-level item.
                let target = destination.appendingPathComponent(entry.name)
                guard !FileManager.default.fileExists(atPath: target.path),
                      (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                    throw APAError.message("目标存在同名项目：\(entry.name)。未覆盖，请改名或选择其它目录。")
                }
            }
            try self.measureCopyToMac(snapshot.entries, parent: snapshot.parent, storage: s, cancel: c)
            for entry in snapshot.entries {
                try self.copyToMac(entry, snapshot.parent, destination, 0, storage: s, cancel: c)
            }
        }
    }
    func shutdownClipboard(_ completion: @escaping () -> Void) {
        finderClipboard.releaseClipboard()
        completion()
    }
    private func measureCopyToMac(_ items: [Entry], parent: String, storage s: Storage, cancel c: Cancellation, depth: Int = 0) throws {
        try c.check(); guard depth < 128 else { throw APAError.message("目录嵌套过深") }
        for item in items {
            if item.directory { try measureCopyToMac(s.list(Names.path(parent,item.name),c),parent:Names.path(parent,item.name),storage:s,cancel:c,depth:depth+1) }
            else { transferExpected += item.size; transferFiles += 1 }
        }
    }
    private func copyToMac(_ entry: Entry, _ remote: String, _ local: URL, _ depth: Int, storage s: Storage, cancel c: Cancellation, targetName: String? = nil) throws {
                try c.check(); guard depth < 128 else { throw APAError.message("目录嵌套过深") }; try Names.component(entry.name)
                let target = local.appendingPathComponent(targetName ?? entry.name)
                guard !FileManager.default.fileExists(atPath:target.path) else { throw APAError.message("拷贝目标已存在：\(target.lastPathComponent)。请选择空目录。") }
                if entry.directory {
                    try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
                    for child in try s.list(Names.path(remote,entry.name),c) { try copyToMac(child,Names.path(remote,entry.name),target,depth+1,storage:s,cancel:c) }
                } else { self.lastFileDone = 0; self.fileIndex += 1; try s.download(entry,parent:remote,to:target,overwrite:false,cancel:c) { self.progress(entry.name,$0,$1) } }
            }

    private func nextPromise() {
        guard !busy else { return }
        if pendingPromises.isEmpty { promising = false; return }
        pendingPromises.removeFirst().run()
    }
    func fulfillFilePromise(_ entry: Entry, part: String, folder: String, sourceID: String, to url: URL, completion: @escaping (Error?) -> Void) {
        guard (!busy || promising), self.sourceID == sourceID else { completion(APAError.message("来源已切换或正在执行其它操作，请重新拖出文件。")); return }
        promising = true
        pendingPromises.append((run: {
            guard self.sourceID == sourceID else { completion(APAError.cancelled); self.nextPromise(); return }
            self.operation("正在拷贝文件…",transfer:true) { c in
                do {
                    let s = try self.backend(); try s.mount(part,c)
                    try self.measureCopyToMac([entry],parent:folder,storage:s,cancel:c)
                    try self.copyToMac(entry,folder,url.deletingLastPathComponent(),0,storage:s,cancel:c,targetName:url.lastPathComponent)
                    completion(nil)
                } catch { completion(error); throw error }
            }
        }, cancel: { completion(APAError.cancelled) }))
        nextPromise()
    }
}
