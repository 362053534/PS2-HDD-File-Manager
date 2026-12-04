import AppKit
import APACore

extension BrowserController {
    @MainActor func checkFinderClipboard(_ root: URL) async throws {
        func wait() async throws {
            let end=Date().addingTimeInterval(60)
            while model.busy { guard Date()<end else { throw APAError.message("clipboard UI operation timed out: \(model.status)") }; try await Task.sleep(nanoseconds:30_000_000) }
            if let failure=model.failure { throw APAError.message(failure) }
        }
        func check(_ ok: Bool, _ claim: String) throws {
            guard ok else { throw APAError.message(claim+"; "+model.status) }; print("PASS Finder: "+claim); fflush(stdout)
        }
        model.open(root.appendingPathComponent("fixture.img")); try await wait()
        guard let index=model.entries.firstIndex(where:{$0.name=="+Clipboard"}) else { throw APAError.message("missing disposable fixture partition") }
        table.selectContextRow(index); NSApp.sendAction(table.doubleAction!,to:table.target,from:table); try await wait()
        try check(model.partition=="+Clipboard","actual browser opens test partition")
        table.selectContextRow(0)
        // Exact context menu/keyboard command route, not a synthetic clipboard writer.
        perform(.copy); try await wait()
        try check(NSApp.modalWindow==nil,"copy command has no destination folder dialog")
        try check(model.status.contains("已拷贝文件引用"),"copy command publishes native file references")
        let urls=NSPasteboard.general.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
        try check(urls.count==1,"general clipboard contains the selected directory")
        if CommandLine.arguments.contains("--finder-cold-copy-test") {
            print("FINDER_SOURCE \(urls[0].path)"); print("FINDER_READY_COLD"); fflush(stdout)
            return // Metadata and references only; Finder must fetch the first data bytes.
        }
        let output=root.appendingPathComponent("finder-output-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        let destination=output.appendingPathComponent("目录 空格")
        // FileManager reads on a background thread; the UI must remain responsive.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
            DispatchQueue.global(qos:.userInitiated).async {
                do { try FileManager.default.copyItem(at:urls[0],to:destination); continuation.resume() }
                catch { continuation.resume(throwing:error) }
            }
        }
        let data=try Data(contentsOf:destination.appendingPathComponent("游戏 中文.bin"))
        let expected=try Data(contentsOf:root.appendingPathComponent("payload.bin"))
        try check(data==expected,"native filesystem copies actual PFS bytes through range reader")
        let empty=try Data(contentsOf:destination.appendingPathComponent("empty.bin"))
        try check(empty.isEmpty,"recursive copy preserves empty file")
        try check(FinderClipboard.isVirtualURL(urls[0]),"self-paste protection recognizes virtual source")
        do {
            try FileManager.default.removeItem(at:urls[0].appendingPathComponent("游戏 中文.bin"))
            throw APAError.message("readonly bridge allowed deleting a source")
        } catch let error as APAError { throw error } catch { print("PASS Finder: source delete is denied") }
        try check(!FileManager.default.createFile(atPath:urls[0].appendingPathComponent("forbidden.bin").path,contents:Data([1])),"source create/write is denied")
        let portFile=root.appendingPathComponent("network-port.txt")
        if let text=try? String(contentsOf:portFile), let port=UInt16(text.trimmingCharacters(in:.whitespacesAndNewlines)) {
            let savedHost=model.host, savedPreference=UserDefaults.standard.object(forKey:"PfsNetIP")
            defer { model.host=savedHost; if let savedPreference { UserDefaults.standard.set(savedPreference,forKey:"PfsNetIP") } else { UserDefaults.standard.removeObject(forKey:"PfsNetIP") } }
            model.host="127.0.0.1"; model.connect(port:port); try await wait()
            model.navigate(model.entries.first!); try await wait()
            guard let fileIndex=model.entries.firstIndex(where:{$0.name=="游戏 中文.bin"}) else { throw APAError.message("network fixture listing missing file") }
            table.selectContextRow(fileIndex); perform(.copy); try await wait()
            let networkURLs=NSPasteboard.general.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
            try check(networkURLs.count==1,"network browser copy publishes selected file reference")
            let to=root.appendingPathComponent("network-copy-"+UUID().uuidString+".bin")
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                DispatchQueue.global(qos:.userInitiated).async {
                    do { try FileManager.default.copyItem(at:networkURLs[0],to:to); continuation.resume() }
                    catch { continuation.resume(throwing:error) }
                }
            }
            try check(try Data(contentsOf:to)==expected,"real APANet control and reverse data sockets deliver exact Finder copy")
            if CommandLine.arguments.contains("--finder-large-test") {
                table.selectContextRow(model.entries.firstIndex(where:{$0.name=="大文件 6GiB.bin"})!)
                perform(.copy); try await wait()
                let largeURLs=NSPasteboard.general.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
                let large=root.appendingPathComponent("large-copy-"+UUID().uuidString+".bin")
                print("LARGE_DESTINATION \(large.path)"); fflush(stdout)
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                    DispatchQueue.global(qos:.userInitiated).async {
                        do { try FileManager.default.copyItem(at:largeURLs[0],to:large); continuation.resume() }
                        catch { continuation.resume(throwing:error) }
                    }
                }
                let size=try large.resourceValues(forKeys:[.fileSizeKey]).fileSize
                try check(size==6*1024*1024*1024,"6 GiB file completes through native filesystem and real APANet range sockets")
            }

        }
        print("FINDER_SOURCE \(urls[0].path)"); print("FINDER_DESTINATION \(output.path)"); fflush(stdout)
        // Optional leave-open mode for actual Finder Cmd+V acceptance.
        if CommandLine.arguments.contains("--leave-finder-test-open") { return }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
}
