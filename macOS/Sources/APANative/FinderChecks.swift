import AppKit
import APACore

extension BrowserController {
    @MainActor func checkFinderClipboard(_ root: URL) async throws {
        func wait() async throws {
            let end = Date().addingTimeInterval(60)
            while model.busy {
                guard Date() < end else { throw APAError.message("Clipboard operation timed out: \(model.status)") }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            render()
        }
        func check(_ ok: Bool, _ claim: String) throws {
            guard ok else { throw APAError.message(claim + "; " + model.status) }
            print("PASS Finder: " + claim); fflush(stdout)
        }
        func find(_ view: NSView, _ title: String) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { find($0, title) }.first
        }
        func clearByButton(_ response: String) async throws {
            guard let button = find(view, "清理文件缓存") else { throw APAError.message("missing clear cache button") }
            button.performClick(nil)
            try await Task.sleep(nanoseconds: 100_000_000)
            guard let sheet = view.window?.attachedSheet, let content = sheet.contentView,
                  let reply = find(content, response) else { throw APAError.message("missing cleanup confirmation") }
            reply.performClick(nil)
            try await Task.sleep(nanoseconds: 100_000_000)
            try await wait()
        }
        let cacheRoot = root.appendingPathComponent("cache", isDirectory: true)
        func batches() throws -> [URL] { try FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil) }
        model.open(root.appendingPathComponent("fixture.img")); try await wait()
        guard let index = model.entries.firstIndex(where: { $0.name == "+Clipboard" }) else { throw APAError.message("missing disposable fixture") }
        table.selectContextRow(index); NSApp.sendAction(table.doubleAction!, to: table.target, from: table); try await wait()
        table.selectContextRow(0); perform(.copy); try await wait()
        try check(NSApp.modalWindow == nil && view.window?.attachedSheet == nil, "copy prepares cache without a destination dialog")
        let urls = AppModel.clipboardURLs()
        try check(urls.count == 1 && urls[0].isFileURL && urls[0].path.hasPrefix(cacheRoot.path + "/"), "general clipboard contains actual cached file URLs")
        let original = root.appendingPathComponent("payload.bin")
        try check(try Data(contentsOf: urls[0].appendingPathComponent("游戏 中文.bin")) == Data(contentsOf: original), "cached Chinese file bytes match source")
        try check(try Data(contentsOf: urls[0].appendingPathComponent("empty.bin")).isEmpty, "directory cache preserves empty files")
        try check(Bundle.main.infoDictionary?["NSServices"] == nil, "Finder dedicated service removed")
        print("FINDER_SOURCE \(urls[0].path)"); fflush(stdout)
        if CommandLine.arguments.contains("--finder-cold-copy-test") {
            print("FINDER_READY_COLD"); fflush(stdout)
            return // External Finder copy/GUI acceptance consumes the real cached URL.
        }
        let output = root.appendingPathComponent("finder-output", isDirectory: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                do { try FileManager.default.copyItem(at: urls[0], to: output); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
        try check(try Data(contentsOf: output.appendingPathComponent("游戏 中文.bin")) == Data(contentsOf: original), "ordinary filesystem copy from clipboard URL preserves contents")
        perform(.copy); try await wait()
        try check(try batches().count == 2 && FileManager.default.fileExists(atPath: urls[0].path), "second copy preserves prior cache references until manual cleanup")
        try await clearByButton("取消")
        try check(try batches().count == 2, "cancelled cleanup retains cache")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("unrelated clipboard", forType: .string)
        try await clearByButton("清理")
        try check(try batches().isEmpty, "confirmed button removes all cached batches")
        try check(NSPasteboard.general.string(forType: .string) == "unrelated clipboard", "cleanup preserves unrelated clipboard")
        try check(FileManager.default.fileExists(atPath: output.appendingPathComponent("游戏 中文.bin").path), "cleanup preserves pasted destination")
        perform(.copy); try await wait()
        try await clearByButton("清理")
        try check(AppModel.clipboardURLs().isEmpty, "cleanup clears only cached file clipboard references")
        try check(try batches().isEmpty, "repeated manual cleanup is safe")
        // Preserve multiple top-level clipboard items (including a zero-byte file).
        guard let directory = model.entries.first(where: { $0.name == "目录 空格" }) else { throw APAError.message("fixture directory disappeared") }
        model.navigate(directory); try await wait()
        model.selected = Set(model.entries.map(\.name)); render(); perform(.copy); try await wait()
        let multiple = AppModel.clipboardURLs()
        try check(multiple.count == 2 && Set(multiple.map(\.lastPathComponent)) == ["游戏 中文.bin", "empty.bin"], "multi-selection publishes every cached file on general clipboard")
        try await clearByButton("清理")
        try check(try batches().isEmpty, "multi-selection cache is fully removed by button")
        model.up(); try await wait()
        // Exercise the actual browser paste route using the original local file.
        let input = root.appendingPathComponent("incoming-original.bin")
        try FileManager.default.copyItem(at: original, to: input)
        NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([NSURL(fileURLWithPath: input.path)])
        perform(.paste); try await wait()
        try check(model.entries.contains { $0.name == input.lastPathComponent && $0.size == 1_048_581 }, "Mac clipboard paste writes original file into actual PFS image")
        try check(try batches().isEmpty, "Mac to PFS paste creates no clipboard file cache")
        let dragged = root.appendingPathComponent("dragged-original.bin")
        try FileManager.default.copyItem(at: original, to: dragged)
        model.copyLocalItemsToPfs([dragged]); try await wait()
        try check(model.entries.contains { $0.name == dragged.lastPathComponent && $0.size == 1_048_581 }, "drag-in shared handler writes original file into actual PFS image")
        try check(try batches().isEmpty, "drag-in handler creates no clipboard file cache")
        // A stale browser selection must not publish a partial cache or lose the old clipboard.
        let saved = model.entries
        model.entries = [Entry("missing-source.bin", directory: false, size: 9)]
        model.selected = ["missing-source.bin"]; render()
        model.copySelected(); try await wait()
        try check(try batches().isEmpty && AppModel.clipboardURLs() == [input], "failed preparation removes partial batch and preserves prior clipboard")
        if let sheet = view.window?.attachedSheet { view.window?.endSheet(sheet) }
        model.failure = nil; model.entries = saved; model.selected = []; render()
        // Root symlinks fail closed; symlinks inside cache are unlinked without following them.
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let sentinel = outside.appendingPathComponent("keep.bin"); try Data([1, 2, 3]).write(to: sentinel)
        let cache = FinderClipboard(root: cacheRoot)
        let link = cacheRoot.appendingPathComponent("legacy-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        _ = try cache.clear()
        try check(try Data(contentsOf: sentinel) == Data([1, 2, 3]), "cache child symlink cleanup preserves outside data")
        let redirected = root.appendingPathComponent("redirected")
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: outside)
        var refused = false
        do { _ = try FinderClipboard(root: redirected).clear() } catch { refused = true }
        try check(refused && FileManager.default.fileExists(atPath: sentinel.path), "redirected cache root is refused")
        if !CommandLine.arguments.contains("--leave-finder-test-open") { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
}
