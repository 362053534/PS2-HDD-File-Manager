import Foundation
import Darwin

extension CoreTests {
    func testNetworkOverviewPublishesBeforeCapacityWithoutRawReads() throws {
        let published = DispatchSemaphore(value:0)
        let (port,done) = try server { peer in
            let (cmd,payload) = try self.request(peer); XCTAssertEqual(cmd,0x10)
            var flags = Wire(payload); XCTAssertEqual(try flags.get(UInt32.self),1)
            var response = Wire(); response.put(UInt32(3))
            for (name,kind) in [("+OPL",UInt8(2)),("PP.HDL.GAME",UInt8(0)),("__common",UInt8(3))] {
                try response.putString(name); response.put(kind); response.put(UInt64(128*1024*1024))
            }
            try self.reply(peer,response.bytes)
            // The only next request is capacity, never per-header READ_SECTORS.
            XCTAssertEqual(try self.request(peer).0,0x11)
            XCTAssertTrue(published.wait(timeout:.now()) == .success)
            var capacity = Wire(); capacity.put(UInt64(1024*1024*1024)); capacity.put(UInt64(256*1024*1024))
            try self.reply(peer,capacity.bytes)
        }
        let storage = try NetworkStorage(host:"127.0.0.1",port:port,cancel:Cancellation())
        defer { storage.disconnect() }
        var publications = 0
        let backend: Storage = storage
        let result = try backend.overview(Cancellation(),progress:{ partial in
            publications += 1
            XCTAssertEqual(partial.entries.map(\.name),["+OPL","__common"])
            XCTAssertTrue(partial.total == nil && partial.free == nil && partial.validatedLayout == nil)
            // The server's main-extent size must not be exposed as an exact total.
            XCTAssertTrue(partial.entries.allSatisfy { $0.size == 0 })
            published.signal()
        })
        XCTAssertEqual(publications,1); XCTAssertEqual(result.entries.count,2)
        XCTAssertEqual(result.total,UInt64(1024*1024*1024)); XCTAssertEqual(result.free,UInt64(256*1024*1024))
        XCTAssertTrue(result.validatedLayout == nil)
        wait(for:[done],timeout:10)
    }
    func testNetworkOverviewRejectsDuplicatePartitionMetadata() throws {
        let (port,done) = try server { peer in
            XCTAssertEqual(try self.request(peer).0,0x10)
            var response = Wire(); response.put(UInt32(2))
            for _ in 0..<2 { try response.putString("+OPL"); response.put(UInt8(2)); response.put(UInt64(1)) }
            try self.reply(peer,response.bytes)
        }
        let storage = try NetworkStorage(host:"127.0.0.1",port:port,cancel:Cancellation())
        XCTAssertThrowsError(try storage.overview(Cancellation())); storage.disconnect()
        wait(for:[done],timeout:10)
    }
    func testLocalDiscoveryIsShallowButOverviewAndWriteLayoutAreFresh() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("apa-connect-\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at:file) }
        let first = header(next:0x40000), validSecond = header(start:0x40000)
        try first.write(to:file)
        let writer = try FileHandle(forWritingTo:file); defer { try? writer.close() }
        try writer.truncate(atOffset:512*1024*1024)
        var corrupt = validSecond; corrupt[4] ^= 1
        try writer.seek(toOffset:128*1024*1024); try writer.write(contentsOf:corrupt)
        // Recognition must not read the corrupt second header. Selection must.
        let storage = try LocalStorage(device:file,tool:URL(fileURLWithPath:"/unused"))
        XCTAssertThrowsError(try storage.overview(Cancellation()))
        try writer.seek(toOffset:128*1024*1024); try writer.write(contentsOf:validSecond)
        let overview = try storage.overview(Cancellation())
        XCTAssertEqual(overview.validatedLayout?.partitions.count,2)
        // Display results must never turn layout() into a stale write cache.
        try writer.seek(toOffset:128*1024*1024); try writer.write(contentsOf:corrupt)
        XCTAssertThrowsError(try storage.layout(Cancellation()))
        let cancelled = Cancellation(); cancelled.cancel()
        XCTAssertThrowsError(try storage.layout(cancelled))
    }
}
