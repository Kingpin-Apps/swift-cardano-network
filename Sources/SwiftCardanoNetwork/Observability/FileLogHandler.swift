import Foundation
import Logging

/// A `LogHandler` that appends formatted log lines to a file on disk.
///
/// All handlers for the same file, in this process, share a single thread-safe writer,
/// which preserves value semantics for `metadata` and `logLevel` while ensuring no
/// interleaving of concurrent log entries. The file is opened in append mode, so lines
/// that other writers added are never overwritten.
///
/// A line that cannot be written, for example because the disk is full, is dropped.
public struct FileLogHandler: LogHandler, @unchecked Sendable {
    public var metadata: Logger.Metadata = [:]
    public var logLevel: Logger.Level = .info
    public var metadataProvider: Logger.MetadataProvider?

    private let label: String
    /// Shared, reference-typed writer so copies of this handler all go to the same file.
    private let writer: FileWriter

    /// Create a handler that writes to `fileURL`, creating the file if it does not exist.
    public init(label: String, fileURL: URL) throws {
        self.label = label
        self.writer = try FileWriter.shared(for: fileURL)
    }

    /// Write through a handle that the caller opened. For tests.
    init(label: String, fileHandle: FileHandle) {
        self.label = label
        self.writer = FileWriter(fileHandle: fileHandle)
    }

    public func log(event: LogEvent) {
        let merged = self.metadata.merging(event.metadata ?? [:]) { _, new in new }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var line = "\(timestamp) \(event.level.rawValue.uppercased()) [\(label)] \(event.message)"
        if !merged.isEmpty {
            line += " \(merged)"
        }
        line += "\n"
        writer.write(line)
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
}

// MARK: - FileWriter

extension FileLogHandler {
    /// Thread-safe coordinator for a single open log file.
    fileprivate final class FileWriter: @unchecked Sendable {
        /// A device and inode number, which name a file whatever its path is.
        private struct FileID: Hashable {
            let device: UInt64
            let inode: UInt64

            init(_ info: stat) {
                device = UInt64(truncatingIfNeeded: info.st_dev)
                inode = UInt64(truncatingIfNeeded: info.st_ino)
            }
        }

        private struct Weak {
            weak var writer: FileWriter?
        }

        /// The writers in use. A file that was moved away or deleted has another
        /// identity than the new one at its path, which so gets a new writer.
        private static let writers = Locked<[FileID: Weak]>([:])

        private let fileHandle: FileHandle
        private let lock = NSLock()
        private var hasReportedFailure = false

        init(fileHandle: FileHandle) {
            self.fileHandle = fileHandle
        }

        static func shared(for url: URL) throws -> FileWriter {
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            // Closes the descriptor when the handle is not needed any more.
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return FileWriter(fileHandle: handle) }
            let id = FileID(info)
            return writers.withLock { writers in
                if let writer = writers[id]?.writer { return writer }
                writers = writers.filter { $0.value.writer != nil }
                let writer = FileWriter(fileHandle: handle)
                writers[id] = Weak(writer: writer)
                return writer
            }
        }

        func write(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            do {
                try fileHandle.write(contentsOf: Data(text.utf8))
            } catch {
                // Logging must never stop the application. Say so once.
                guard !hasReportedFailure else { return }
                hasReportedFailure = true
                try? FileHandle.standardError.write(
                    contentsOf: Data("Cannot write to the log file: \(error)\n".utf8))
            }
        }
    }
}
