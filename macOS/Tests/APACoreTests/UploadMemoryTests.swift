import Foundation
import Darwin

extension CoreTests {
    private func residentBytes() throws -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw APAError.message("task_info failed: \(result)") }
        return UInt64(info.resident_size)
    }

    func testUploadMemoryIsBoundedOnLongRunningWorker() throws {
        // Exercise the real upload path, with no per-chunk pool in this caller.
        // The mock drains data in bounded pools so only the client is measured.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("apa-memory-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at:file) }
        let total: UInt64 = 256 * 1024 * 1024
        guard FileManager.default.createFile(atPath:file.path,contents:nil) else { throw APAError.message("fixture create failed") }
        try autoreleasepool {
            let f = try FileHandle(forWritingTo:file); defer { try? f.close() }
            let block = Data((0..<1024*1024).map { UInt8(truncatingIfNeeded:$0*37+11) })
            for _ in 0..<256 { try f.write(contentsOf:block) }
        }
        let (port,done) = try server { peer in
            let (cmd,payload) = try self.request(peer); XCTAssertEqual(cmd,0x30)
            var begin = Wire(payload); _ = try begin.string(); _ = try begin.string()
            XCTAssertEqual(try begin.get(UInt64.self),total)
            try self.reply(peer)
            let data = try TCPSocket.connect("127.0.0.1",port:45062,cancel:nil); defer { data.close() }
            var received: UInt64 = 0
            while received < total {
                try autoreleasepool {
                    let chunk = try data.read(Int(min(512*1024,total-received)),cancel:nil)
                    // Check every received byte without retaining the upload.
                    XCTAssertTrue(chunk.enumerated().allSatisfy { $0.element == UInt8(truncatingIfNeeded:$0.offset*37+11) })
                    received += UInt64(chunk.count)
                }
            }
            XCTAssertEqual(try self.request(peer).0,0x31); try self.reply(peer)
        }
        let client = try NetworkStorage(host:"127.0.0.1",port:port,cancel:Cancellation())
        defer { client.disconnect() }
        let baseline = try residentBytes()
        var peak = baseline, measured = false
        var last: UInt64 = 0
        try client.upload(file,parent:"/TEST",overwrite:false,cancel:Cancellation()) { sent,size in
            XCTAssertEqual(size,total); XCTAssertTrue(sent >= last); last = sent
            if let rss = try? self.residentBytes() { peak = max(peak,rss); measured = true }
        }
        wait(for:[done],timeout:60)
        XCTAssertEqual(last,total); XCTAssertTrue(measured)
        let growth = peak-baseline
        print("UPLOAD_MEMORY bytes=\(total) peakResidentGrowth=\(growth) limit=67108864")
        XCTAssertTrue(growth < 64*1024*1024)
    }
}
