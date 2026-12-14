import Foundation
import os
import TestKitShared

/// Thin `os.Logger` wrapper. Log messages go to the system log, never to disk
/// in the App Group, so the extension stays cheap.
struct ExtensionLogger {
    private let logger: Logger

    init(subsystem: String = TestKitConstants.tunnelLogSubsystem) {
        logger = Logger(subsystem: subsystem, category: "tunnel")
    }

    func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }

    func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}
