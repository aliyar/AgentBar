import OSLog

/// The kit's loggers, under the app's subsystem so `make logs` shows them beside the
/// app's own lines. Nothing that identifies a person or holds a token is ever logged.
enum Log {
    static let accounts = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AgentBarKit", category: "accounts")
}
