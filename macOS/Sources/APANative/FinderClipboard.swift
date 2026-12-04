import AppKit
import APACore
import Darwin

/// Explicit disk cache for PFS -> Finder clipboard copies only.
/// Finder provides no copy-completed callback: successful batches live until
/// the user confirms cleanup, including across source changes and app exits.
final class FinderClipboard {
    private static var ownedChange = -1
    static var defaultRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fengge.apa-file-manager.mac/Clipboard", isDirectory: true)
    }
    let root: URL
    init(root: URL = FinderClipboard.defaultRoot) { self.root = root.standardizedFileURL }
    // Never follow a replacement symlink when creating or clearing our cache.
    private func directory(_ url: URL, create: Bool) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if !create { return false }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard lstat(url.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_uid == getuid() else {
            throw APAError.message("文件缓存路径不是当前用户拥有的普通目录，已拒绝操作。")
        }
        return true
    }
    private func validateRoot(create: Bool) throws -> Bool {
        guard try directory(root.deletingLastPathComponent(), create: create) else { return false }
        return try directory(root, create: create)
    }
    func begin() throws -> URL {
        _ = try validateRoot(create: true)
        let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return batch
    }
    func discard(_ batch: URL) throws {
        guard batch.deletingLastPathComponent().standardizedFileURL == root,
              UUID(uuidString: batch.lastPathComponent) != nil else {
            throw APAError.message("拒绝清理缓存目录以外的文件。")
        }
        if try validateRoot(create: false), FileManager.default.fileExists(atPath: batch.path) {
            try FileManager.default.removeItem(at: batch)
        }
    }
    func contains(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let resolved = url.resolvingSymlinksInPath().path
        return path == root.path || path.hasPrefix(root.path + "/") ||
            resolved == root.path || resolved.hasPrefix(root.path + "/")
    }
    static func publish(_ urls: [URL]) throws {
        // Existing regular disk files, using native NSURL writers, not promises
        // or mounted/network URLs on the general clipboard.
        let board = NSPasteboard.general
        let writers = urls.map { NSURL(fileURLWithPath: $0.path) }
        board.clearContents()
        guard !writers.isEmpty, board.writeObjects(writers) else {
            throw APAError.message("无法将缓存文件放入剪贴板。")
        }
        ownedChange = board.changeCount
    }
    static var ownsClipboard: Bool { ownedChange >= 0 && NSPasteboard.general.changeCount == ownedChange }
    func releaseCachedClipboard() {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.contains(where: contains) { NSPasteboard.general.clearContents() }
    }
    /// User-authorized cleanup only. Does not create cache directories.
    /// The Clipboard directory is also the historic application's content cache.
    func clear() throws -> Int {
        guard try validateRoot(create: false) else { return 0 }
        let items = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for item in items { try FileManager.default.removeItem(at: item) }
        return items.count
    }
}
