import Darwin
import Foundation

protocol HistoryPackageCommitting: Sendable {
    func commit(staged: URL, destination: URL) throws
}

/// Both directories are siblings on the same volume. A swap publishes the
/// entire revision atomically; the old package remains at the staging path.
struct AtomicHistoryPackageCommitter: HistoryPackageCommitting {
    func commit(staged: URL, destination: URL) throws {
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
