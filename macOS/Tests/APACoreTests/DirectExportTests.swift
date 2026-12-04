import Foundation
import Darwin

extension CoreTests {
    func testDirectExportFailuresPreserveDestinationAndNeverStage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apa-direct-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let image = root.appendingPathComponent("disk.img"); try header().write(to:image)
        let file = try FileHandle(forWritingTo:image); try file.truncate(atOffset:256*1024*1024); try file.close()
        let destination = root.appendingPathComponent("target.iso")
        let original = Data("keep old target".utf8)
        let payload = Data([0,10,13,26,255,128,1])
        for mode in ["ok","empty","short","extra","nonzero","bad","large","cancel","old"] {
            let tool = root.appendingPathComponent("source-"+mode)
            let script = """
#!/usr/bin/env python3
import sys,struct,time
lines=sys.stdin.buffer.read().splitlines()
assert len(lines)==3 and lines[1]==b'+OPL'
mode='\(mode)'
payload=bytes([0,10,13,26,255,128,1])
if mode=='old':sys.stdout.buffer.write(b'old tool banner');sys.exit(0)
sys.stderr.buffer.write(b'driver diagnostics\\n'*20000);sys.stderr.buffer.flush()
size=0 if mode=='empty' else (2**32+7 if mode=='large' else len(payload))
sys.stdout.buffer.write((b'BADMAGIC' if mode=='bad' else b'APASTR01')+struct.pack('<Q',size));sys.stdout.buffer.flush()
if mode=='cancel':time.sleep(30)
if mode!='empty':sys.stdout.buffer.write(payload[:-1] if mode=='short' else payload)
if mode=='extra':sys.stdout.buffer.write(b'x')
sys.exit(3 if mode=='nonzero' else 0)
"""
            try script.write(to:tool,atomically:false,encoding:.utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:tool.path)
            try original.write(to:destination)
            let local = try LocalStorage(device:image,tool:tool), cancel = Cancellation()
            try local.mount("+OPL",cancel)
            let expected: UInt64 = mode == "empty" ? 0 : (mode == "large" ? (1<<32)+7:7)
            if mode == "cancel" { DispatchQueue.global().asyncAfter(deadline:.now()+0.2) { cancel.cancel() } }
            var observedDestinationOnlyPart = false, succeeded = false
            let start = Date()
            do {
                try local.download(Entry("游戏 空格.iso",directory:false,size:expected),parent:"/DVD",to:destination,cancel:cancel) { _,_ in
                    if let contents = try? FileManager.default.contentsOfDirectory(atPath:root.path) {
                        observedDestinationOnlyPart = observedDestinationOnlyPart || contents.contains { $0.hasPrefix(".apa-export-") && $0.hasSuffix(".part") }
                    }
                }
                succeeded = true
            } catch { }
            XCTAssertEqual(succeeded,mode == "ok" || mode == "empty")
            XCTAssertEqual(try Data(contentsOf:destination),mode == "ok" ? payload : (mode == "empty" ? Data():original))
            if mode == "ok" {
                // Finder refuses a file which appears while bytes are streaming.
                let raced = root.appendingPathComponent("race.iso")
                var rejected = false
                do {
                    try local.download(Entry("游戏 空格.iso",directory:false,size:expected),parent:"/DVD",to:raced,overwrite:false,cancel:Cancellation()) { _,_ in
                        if !FileManager.default.fileExists(atPath:raced.path) { try? original.write(to:raced) }
                    }
                } catch { rejected = true }
                XCTAssertTrue(rejected)
                XCTAssertEqual(try Data(contentsOf:raced),original)
            }
            let contents = try FileManager.default.contentsOfDirectory(atPath:root.path)
            XCTAssertTrue(!contents.contains { $0.hasPrefix(".apa-export-") })
            if mode == "ok" || mode == "empty" { XCTAssertTrue(observedDestinationOnlyPart) }
            if mode == "cancel" { XCTAssertTrue(Date().timeIntervalSince(start)<3) }
        }
    }
}
