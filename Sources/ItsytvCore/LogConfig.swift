import Foundation
#if canImport(os)
import os
#endif

public enum ItsytvCoreLog {
    /// Set to `true` to enable verbose logging from ItsytvCore.
    public static var verbose = false
}

struct CoreLog {
    #if canImport(os)
    private let logger: Logger
    #else
    private let category: String
    #endif

    init(category: String) {
        #if canImport(os)
        logger = Logger(subsystem: "com.itsytv.app", category: category)
        #else
        self.category = category
        #endif
    }

    func info(_ message: String) {
        guard ItsytvCoreLog.verbose else { return }
        #if canImport(os)
        logger.info("\(message, privacy: .public)")
        #else
        write("info", message)
        #endif
    }

    func debug(_ message: String) {
        guard ItsytvCoreLog.verbose else { return }
        #if canImport(os)
        logger.debug("\(message, privacy: .public)")
        #else
        write("debug", message)
        #endif
    }

    func warning(_ message: String) {
        #if canImport(os)
        logger.warning("\(message, privacy: .public)")
        #else
        write("warning", message)
        #endif
    }

    func error(_ message: String) {
        #if canImport(os)
        logger.error("\(message, privacy: .public)")
        #else
        write("error", message)
        #endif
    }

    #if !canImport(os)
    private func write(_ level: String, _ message: String) {
        FileHandle.standardError.write(Data("[ItsytvCore/\(category)] \(level): \(message)\n".utf8))
    }
    #endif
}
