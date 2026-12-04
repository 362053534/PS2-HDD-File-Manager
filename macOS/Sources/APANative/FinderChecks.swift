import AppKit
import APACore

extension BrowserController {
    @MainActor func checkFinderClipboard(_ root: URL) async throws {
        func wait() async throws {
            let end = Date().addingTimeInterval(60)
            while model.busy {
                guard Date() < end else { throw APAError.message("Finder copy timed out: \(model.status)") }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            if let failure = model.failure { throw APAError.message(failure) }
        }
        func check(_ ok: Bool, _ claim: String) throws {
            guard ok else { throw APAError.message(claim + "; " + model.status) }
            print("PASS Finder: " + claim); fflush(stdout)
        }
        model.open(root.appendingPathComponent("fixture.img")); try await wait()
        guard let index = model.entries.firstIndex(where: { $0.name == "+Clipboard" }) else { throw APAError.message("missing disposable fixture") }
        table.selectContextRow(index); NSApp.sendAction(table.doubleAction!, to: table.target, from: table); try await wait()
        table.selectContextRow(0); perform(.copy); try await wait()
        try check(NSApp.modalWindow == nil, "copy has no destination dialog")
        try check(FinderClipboard.ownsClipboard, "copy publishes private selection token")
        try check(AppModel.clipboardURLs().isEmpty, "clipboard exposes no mounted or staged file URLs")
        let output = root.appendingPathComponent("finder-output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        print("FINDER_DESTINATION \(output.path)"); fflush(stdout)
        if CommandLine.arguments.contains("--finder-cold-copy-test") {
            print("FINDER_READY_COLD"); fflush(stdout)
            return // External caller invokes the registered AppKit Service.
        }
        try model.pasteToFinder([output]); try await wait()
        let destination = output.appendingPathComponent("目录 空格")
        try check(try Data(contentsOf: destination.appendingPathComponent("游戏 中文.bin")) == Data(contentsOf: root.appendingPathComponent("payload.bin")), "direct PFS stream preserves bytes")
        try check(try Data(contentsOf: destination.appendingPathComponent("empty.bin")).isEmpty, "recursive copy preserves empty files")
        try model.pasteToFinder([output]); try await waitAllowingFailure()
        try check(model.status.contains("同名"), "duplicate paste refuses overwrite")
        if let sheet = view.window?.attachedSheet { view.window?.endSheet(sheet) }
        model.failure = nil
        do { try model.pasteToFinder([]); throw APAError.message("empty target accepted") }
        catch { try check(error.localizedDescription.contains("目标文件夹"), "missing Finder folder rejected") }
        let saved = NSPasteboard.general.string(forType: FinderClipboard.type)!
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(UUID().uuidString, forType: FinderClipboard.type)
        do { try model.pasteToFinder([output]); throw APAError.message("forged token accepted") }
        catch { try check(error.localizedDescription.contains("失效"), "forged or expired selection rejected") }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(saved, forType: FinderClipboard.type)
        if !CommandLine.arguments.contains("--leave-finder-test-open") { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    @MainActor private func waitAllowingFailure() async throws {
        let end = Date().addingTimeInterval(30)
        while model.busy {
            guard Date() < end else { throw APAError.message("conflict test timeout") }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }
}
