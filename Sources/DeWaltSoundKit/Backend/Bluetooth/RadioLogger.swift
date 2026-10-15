#if canImport(OSLog)
import OSLog
#endif

struct RadioLogger: Sendable {
    #if canImport(OSLog)
    private let logger = Logger(subsystem: "com.novem.DeWaltSound", category: "Bluetooth")
    #endif

    func info(_ message: String) {
        #if canImport(OSLog)
        logger.info("\(message, privacy: .public)")
        #endif
    }

    func debug(_ message: String) {
        #if canImport(OSLog)
        logger.debug("\(message, privacy: .public)")
        #endif
    }

    func error(_ message: String) {
        #if canImport(OSLog)
        logger.error("\(message, privacy: .public)")
        #endif
    }
}
