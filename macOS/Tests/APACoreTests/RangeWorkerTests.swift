import Foundation
import Darwin

extension CoreTests {
    func testRangeWorkerExitReportsErrorWithoutSIGPIPE() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("apa-range-exit-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let tool=root.appendingPathComponent("closed-reader")
        let script="""
#!/usr/bin/python3
import os,sys,struct,time
for _ in range(3):sys.stdin.buffer.readline()
os.close(0)
os.write(1,b'APARNG01'+struct.pack('<Q',1))
time.sleep(10)
"""
        try script.write(to:tool,atomically:false,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:tool.path)
        let reader=try PfsRangeSession(tool:tool,device:"/fixture.img",partition:"+Test",path:"/file.bin",expected:1,cancel:Cancellation())
        defer { reader.close() }
        XCTAssertThrowsError(try reader.read(offset:0,count:1,cancel:Cancellation()))
    }
}
