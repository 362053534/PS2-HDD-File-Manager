import Foundation
import Darwin

extension CoreTests {
    func testUnsupportedUploadPolicyIsExplicitFailure() throws {
        let nonTCP = try TCPSocket(fd:socket(AF_UNIX,SOCK_STREAM,0))
        defer { nonTCP.close() }
        do {
            try nonTCP.prepareForUpload()
            XCTFail("Non-TCP socket must not report the upload policy as enabled")
        } catch APAError.message(let text) {
            XCTAssertTrue(text.contains("TCP 稳定性设置"))
        } catch {
            XCTFail("Policy configuration must not be classified as a retryable data-channel interruption: \(error)")
        }
    }
    // Observe the actual accepted client data socket during the real PUT/GET
    // progress callback. No test-only hook or substitute upload implementation.
    func acceptedDataBlackholeOption() throws -> Int32 {
        for fd in 0..<min(getdtablesize(),4096) {
            var local = sockaddr_in(), peer = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to:&local) {
                $0.withMemoryRebound(to:sockaddr.self,capacity:1) { getsockname(fd,$0,&size) }
            }
            guard bound == 0, local.sin_family == sa_family_t(AF_INET),
                  UInt16(bigEndian:local.sin_port) == 45062 else { continue }
            size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let connected = withUnsafeMutablePointer(to:&peer) {
                $0.withMemoryRebound(to:sockaddr.self,capacity:1) { getpeername(fd,$0,&size) }
            }
            guard connected == 0, peer.sin_family == sa_family_t(AF_INET),
                  peer.sin_addr.s_addr == inet_addr("127.0.0.1") else { continue }
            var value: Int32 = -1
            size = socklen_t(MemoryLayout.size(ofValue:value))
            guard getsockopt(fd,IPPROTO_TCP,0x209,&value,&size) == 0 else {
                throw APAError.message("TCP policy readback failed: \(errno)")
            }
            return value
        }
        throw APAError.message("Accepted data socket was not found")
    }
}
