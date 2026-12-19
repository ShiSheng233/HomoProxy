import Logging
import os

/// Only constant event names are emitted. Network contents and private configuration stay out.
struct SystemLogHandler: LogHandler {
    var logLevel: Logging.Logger.Level = .info
    var metadata: Logging.Logger.Metadata = [:]
    private let sink: OSLog
    init(label: String) { sink = OSLog(subsystem: "dev.shisheng.homoproxy", category: label) }
    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
    func log(event: LogEvent) {
        let level: OSLogType
        switch event.level {
        case .critical: level = .fault
        case .error: level = .error
        case .debug, .trace: level = .debug
        case .info: level = .info
        default: level = .default
        }
        os_log("%{public}@", log: sink, type: level, String(describing: event.message))
    }

    static func install() {
        LoggingSystem.bootstrap { SystemLogHandler(label: $0) }
    }
}
