import Foundation
import Darwin

/// A failed child must become an I/O error, not terminate the GUI with SIGPIPE.
/// Configure this writer only; preserve the process-wide signal disposition.
enum ChildProcessPipe {
    static func protect(_ writer: FileHandle) throws {
        guard fcntl(writer.fileDescriptor,F_SETNOSIGPIPE,1)==0 else {
            throw APAError.message("无法设置子进程管道保护："+String(cString:strerror(errno)))
        }
    }
}
