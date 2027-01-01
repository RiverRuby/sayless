import Contract
import Darwin
import Foundation

public enum SingleInstanceLockError: Error, Equatable {
    case alreadyRunning
    case openFailed(errnoValue: Int32)
    case lockFailed(errnoValue: Int32)
}

/// Non-blocking exclusive `flock` lock on `$SAYLESS_HOME/app.lock`, matching the legacy Python
/// app (`src/sayless/app.py`) so old and new sayless apps cannot run simultaneously.
public final class SingleInstanceLock {
    public let lockURL: URL
    private let stateLock = NSLock()
    private var fileDescriptor: Int32 = -1

    public var isLocked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return fileDescriptor >= 0
    }

    public init(lockURL: URL = SaylessAppPaths.lockURL) {
        self.lockURL = lockURL
    }

    deinit {
        unlock()
    }

    /// Attempts to acquire an exclusive, non-blocking `flock` on `lockURL`.
    /// Throws `.alreadyRunning` if another process or lock instance holds the lock.
    public func acquire() throws {
        stateLock.lock()
        defer { stateLock.unlock() }

        if fileDescriptor >= 0 {
            return
        }

        let parentDir = lockURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw SingleInstanceLockError.openFailed(errnoValue: errno)
        }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            Darwin.close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                throw SingleInstanceLockError.alreadyRunning
            }
            throw SingleInstanceLockError.lockFailed(errnoValue: err)
        }

        // Write current PID for diagnostics (truncate + write).
        _ = Darwin.ftruncate(fd, 0)
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        let pidString = "\(ProcessInfo.processInfo.processIdentifier)\n"
        pidString.withCString { cstr in
            _ = Darwin.write(fd, cstr, strlen(cstr))
        }

        fileDescriptor = fd
    }

    /// Releases the lock and closes the file descriptor. Safe to call multiple times.
    public func unlock() {
        stateLock.lock()
        let fd = fileDescriptor
        fileDescriptor = -1
        stateLock.unlock()

        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }
}
