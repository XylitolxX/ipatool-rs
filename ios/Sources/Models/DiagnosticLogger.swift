import Darwin
import Foundation
import OSLog
import UIKit

/// Thread-safe, privacy-redacted diagnostic logger combining iOS app lifecycle logs
/// (in-memory ring buffer + bounded cache file) with Rust `ipatool_core` / `ipatool_ffi`
/// `tracing` logs for user issue reports.
final class DiagnosticLogger: @unchecked Sendable {
    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    struct EnvironmentSnapshot {
        let appVersion: String
        let buildNumber: String
        let activeRegion: String?
        let accountCount: Int
        let installMode: String
        let reflectorHost: String
        let trollStoreStatus: String
        let cacheBytes: UInt64
        let activeDownloadCount: Int
        let completedDownloadCount: Int
        let otaCaFingerprint: String
    }

    static let shared = DiagnosticLogger()

    private static let maxMemoryLines = 600
    private static let maxDiskBytes = 128 * 1024

    private let lock = NSLock()
    private let osLogger = Logger(subsystem: "rs.ipatool.ios", category: "diagnostics")
    private let logFileUrl: URL?
    private var appLines: [String] = []
    private var didLoadFromDisk = false

    #if DEBUG
    private var fixtureOverrideLines: [String]?
    #endif

    private init() {
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            // Keep diagnostic logs in a sibling folder outside `Caches/ipatool` so Rust's
            // `clear_cache()` neither counts nor wipes diagnostic logs.
            let dir = caches.appendingPathComponent("ipatool-diagnostics", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("app-diagnostics.log", isDirectory: false)
            self.logFileUrl = url
        } else {
            self.logFileUrl = nil
        }
    }

    func log(_ message: String, level: Level = .info, category: String = "App") {
        let sanitized = Self.redact(message)
        let line = "\(Self.utcTimestampString(Date())) [iOS/\(level.rawValue)] \(category): \(sanitized)"

        switch level {
        case .debug:
            osLogger.debug("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .info:
            osLogger.info("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .warn:
            osLogger.warning("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .error:
            osLogger.error("\(category, privacy: .public): \(sanitized, privacy: .public)")
        }

        lock.lock()
        ensureLoadedLocked()
        appLines.append(line)
        if appLines.count > Self.maxMemoryLines {
            appLines.removeFirst(appLines.count - Self.maxMemoryLines)
        }
        appendLineToDiskLocked(line)
        lock.unlock()
    }

    func mergedLogLines() -> [String] {
        #if DEBUG
        lock.lock()
        let fixture = fixtureOverrideLines
        lock.unlock()
        if let fixture {
            return fixture
        }
        #endif

        lock.lock()
        ensureLoadedLocked()
        let swiftSnapshot = appLines
        lock.unlock()

        let rustSnapshot = recentCoreLogs()
        var combined = swiftSnapshot + rustSnapshot
        // Both iOS and Rust lines start with `YYYY-MM-DDTHH:MM:SS.mmmZ`, so lexicographic
        // ordering on the timestamp prefix interleaves them chronologically.
        combined.sort { lhs, rhs in
            lhs.prefix(24) < rhs.prefix(24)
        }
        return combined
    }

    func totalLineCount() -> Int {
        mergedLogLines().count
    }

    func clearAll() {
        #if DEBUG
        lock.lock()
        fixtureOverrideLines = nil
        lock.unlock()
        #endif

        lock.lock()
        appLines.removeAll()
        didLoadFromDisk = true
        if let url = logFileUrl {
            try? FileManager.default.removeItem(at: url)
        }
        lock.unlock()

        clearCoreLogs()
    }

    func buildReport(snapshot: EnvironmentSnapshot) -> String {
        let osVersion = UIDevice.current.systemVersion
        let deviceModel = Self.hardwareModelIdentifier()
        let localeId = Locale.current.identifier
        let exportedAt = Self.utcTimestampString(Date())
        let activeRegionDisplay = snapshot.activeRegion.flatMap { $0.isEmpty ? nil : $0 } ?? "none"
        let caFpDisplay = snapshot.otaCaFingerprint.isEmpty ? "not initialized" : snapshot.otaCaFingerprint

        var header: [String] = [
            "=== ipatool-rs iOS Diagnostic Log ===",
            "Exported (UTC): \(exportedAt)",
            "App Version: v\(snapshot.appVersion) (\(snapshot.buildNumber))",
            "iOS Version: \(osVersion)",
            "Device: \(deviceModel)",
            "Locale: \(localeId)",
            "Engine: Unicorn-TCI (Zero-JIT)",
            "Accounts: \(snapshot.accountCount) (active region: \(activeRegionDisplay))",
            "Install Mode: \(snapshot.installMode) (reflector: \(snapshot.reflectorHost))",
            "TrollStore: \(snapshot.trollStoreStatus)",
            "Cache Size: \(Formatters.bytes(snapshot.cacheBytes))",
            "Downloads: \(snapshot.activeDownloadCount) active, \(snapshot.completedDownloadCount) saved",
            "OTA CA Fingerprint: \(caFpDisplay)",
            "Log Scope: iOS logs persist across launches; Rust core logs cover the current session only",
            "=====================================",
            "",
        ]

        let lines = mergedLogLines()
        if lines.isEmpty {
            header.append("(No log entries recorded yet.)")
        } else {
            header.append(contentsOf: lines)
        }
        return header.joined(separator: "\n") + "\n"
    }

    func exportTemporaryLogFile(snapshot: EnvironmentSnapshot) -> URL? {
        let report = buildReport(snapshot: snapshot)
        let tempDir = FileManager.default.temporaryDirectory

        if let existing = try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        ) {
            for url in existing
            where url.lastPathComponent.hasPrefix("ipatool-diagnostics-")
                && url.pathExtension == "log"
            {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let filename = "ipatool-diagnostics-\(Self.fileTimestampString(Date())).log"
        let fileUrl = tempDir.appendingPathComponent(filename, isDirectory: false)
        do {
            try report.write(to: fileUrl, atomically: true, encoding: .utf8)
            return fileUrl
        } catch {
            return nil
        }
    }

    #if DEBUG
    func installFixtureLines(_ lines: [String]?) {
        lock.lock()
        fixtureOverrideLines = lines
        lock.unlock()
    }
    #endif

    // MARK: - Privacy Redaction

    static func redact(_ input: String) -> String {
        redactDiagnosticText(text: input)
    }

    // MARK: - Helpers

    static func hardwareModelIdentifier() -> String {
        #if targetEnvironment(simulator)
        if let simModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           !simModel.isEmpty
        {
            return "\(simModel) (Simulator)"
        }
        #endif
        var systemInfo = utsname()
        uname(&systemInfo)
        let raw = withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 1) { cStr in
                String(cString: cStr)
            }
        }
        return raw.isEmpty ? UIDevice.current.model : raw
    }

    private static func utcComponents(for date: Date) -> (tm, Int) {
        let interval = date.timeIntervalSince1970
        let wholeSeconds = floor(interval)
        var secs = time_t(wholeSeconds)
        let millis = max(0, min(999, Int(((interval - wholeSeconds) * 1000.0).rounded(.down))))
        var utc = tm()
        gmtime_r(&secs, &utc)
        return (utc, millis)
    }

    private static func utcTimestampString(_ date: Date) -> String {
        let (utc, millis) = utcComponents(for: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            Int(utc.tm_year) + 1900,
            Int(utc.tm_mon) + 1,
            Int(utc.tm_mday),
            Int(utc.tm_hour),
            Int(utc.tm_min),
            Int(utc.tm_sec),
            millis
        )
    }

    private static func fileTimestampString(_ date: Date) -> String {
        let (utc, _) = utcComponents(for: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            Int(utc.tm_year) + 1900,
            Int(utc.tm_mon) + 1,
            Int(utc.tm_mday),
            Int(utc.tm_hour),
            Int(utc.tm_min),
            Int(utc.tm_sec)
        )
    }

    private func ensureLoadedLocked() {
        guard !didLoadFromDisk else { return }
        didLoadFromDisk = true
        guard let url = logFileUrl,
              let content = try? String(contentsOf: url, encoding: .utf8)
        else { return }
        let loaded = content
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        if loaded.count > Self.maxMemoryLines {
            appLines = Array(loaded.suffix(Self.maxMemoryLines))
        } else {
            appLines = loaded
        }
    }

    private func appendLineToDiskLocked(_ line: String) {
        guard let url = logFileUrl else { return }
        guard let data = (line + "\n").data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > Self.maxDiskBytes
            {
                let trimmed = appLines.suffix(Self.maxMemoryLines / 2).joined(separator: "\n") + "\n"
                try? trimmed.write(to: url, atomically: true, encoding: .utf8)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
