import AppKit
import APACore

/// Only an unguessable selection token is published. Contents stay at the source.
/// Snapshot access is shared by the main thread and the serial storage queue.
final class FinderClipboard {
    static let type = NSPasteboard.PasteboardType("com.fengge.apa.pfs-selection")
    struct Snapshot {
        let token: String
        let entries: [Entry]
        let parent: String
        let partition: String
        let storage: Storage
    }
    private let lock = NSLock()
    private var current: Snapshot?
    func prepare(_ selected: [Entry], parent: String, partition: String, storage: Storage, cancel: Cancellation) throws -> String {
        try cancel.check()
        for entry in selected { try Names.component(entry.name) }
        let snapshot = Snapshot(token: UUID().uuidString, entries: selected, parent: parent, partition: partition, storage: storage)
        lock.lock(); current = snapshot; lock.unlock()
        return snapshot.token
    }
    static func publish(_ token: String) throws {
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(token, forType: type) else { throw APAError.message("无法记录 PFS 拷贝选择") }
    }
    static var ownsClipboard: Bool { NSPasteboard.general.string(forType: type) != nil }
    func snapshot(for token: String) throws -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        guard let current, current.token == token else {
            throw APAError.message("PFS 拷贝选择已失效，请回到客户端重新拷贝。")
        }
        return current
    }
    func revoke() { lock.lock(); current = nil; lock.unlock() }
    func releaseClipboard() {
        lock.lock(); let token = current?.token; current = nil; lock.unlock()
        if let token, NSPasteboard.general.string(forType: Self.type) == token { NSPasteboard.general.clearContents() }
    }
}
