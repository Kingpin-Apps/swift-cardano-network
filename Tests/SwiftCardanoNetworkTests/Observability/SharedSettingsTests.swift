import CoreMetrics
import Foundation
import Logging
import Testing

@testable import SwiftCardanoNetwork

@Suite("Log file writing") struct LogFileTests {

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("scn-\(UUID().uuidString).log")
    }

    private func lines(_ url: URL) throws -> [Substring] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    }

    @Test("loggers for one file keep each other's lines")
    func sharedFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let loggers = try (0..<4).map { index -> Logger in
            let handler = try FileLogHandler(label: "l\(index)", fileURL: url)
            return Logger(label: "l\(index)") { _ in handler }
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, logger) in loggers.enumerated() {
                group.addTask {
                    for line in 0..<200 { logger.error("logger \(index) line \(line)") }
                }
            }
        }
        // Another program appends as well.
        let other = try FileHandle(forWritingTo: url)
        try other.seekToEnd()
        try other.write(contentsOf: Data("other program\n".utf8))
        try other.close()
        loggers[0].error("the last line")

        let written = try lines(url)
        #expect(written.count == 802)
        for index in 0..<4 {
            #expect(written.filter { $0.contains("logger \(index) line ") }.count == 200)
        }
        #expect(written[800] == "other program")
    }

    @Test("a file that was moved away is replaced by a new one")
    func rotatedFile() throws {
        let url = temporaryFile()
        let moved = url.appendingPathExtension("1")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: moved)
        }
        let first = try FileLogHandler(label: "a", fileURL: url)
        Logger(label: "a") { _ in first }.error("one")
        try FileManager.default.moveItem(at: url, to: moved)
        let second = try FileLogHandler(label: "b", fileURL: url)
        Logger(label: "b") { _ in second }.error("two")
        #expect(try lines(url).count == 1)
        #expect(try lines(moved).count == 1)
    }

    @Test("a write that fails does not stop the app")
    func failedWrite() throws {
        // Every write to a handle that is open for reading only fails.
        let handle = try #require(FileHandle(forReadingAtPath: "/dev/null"))
        let handler = FileLogHandler(label: "test", fileHandle: handle)
        let logger = Logger(label: "test") { _ in handler }
        for _ in 0..<3 { logger.error("lost") }
    }
}

@Suite("Metrics options") struct MetricsOptionTests {

    @Test("prefix and global dimensions are applied")
    func identity() {
        var config = MetricsConfig()
        config.namePrefix = "wallet"
        config.globalDimensions = ["region": "eu", "app": "a"]
        let metric = CardanoMetrics.identity(
            CardanoMetrics.handshakeTotal, [("result", "accepted")], config: config)
        #expect(metric.label == "wallet_handshake_total")
        #expect(metric.dimensions.map { "\($0.0)=\($0.1)" } == ["result=accepted", "app=a", "region=eu"])
    }

    @Test("the defaults change nothing, and disabled metrics go nowhere")
    func defaultsAndDisabled() {
        let standard = CardanoMetrics.identity(
            CardanoMetrics.handshakeTotal, [], config: MetricsConfig())
        #expect(standard.label == CardanoMetrics.handshakeTotal)
        #expect(standard.dimensions.isEmpty)
        var config = MetricsConfig()
        config.enabled = false
        let disabled = CardanoMetrics.identity(CardanoMetrics.handshakeTotal, [], config: config)
        #expect(disabled.factory is NOOPMetricsHandler)
    }
}

@Suite("LoggerFactory", .serialized) struct LoggerFactorySettingsTests {

    @Test("settings can be replaced while other tasks make loggers")
    func concurrentConfigure() async {
        defer { LoggerFactory.configure(LoggingConfig()) }
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    for round in 0..<300 {
                        var config = LoggingConfig()
                        config.labelPrefix = "a rather long prefix number \(index) \(round)"
                        config.level = .critical
                        LoggerFactory.configure(fromConnection: config)
                        let label = LoggerFactory.logger(subsystem: "mux").label
                        #expect(label.hasPrefix("a rather long prefix number "))
                    }
                }
            }
        }
    }
}
