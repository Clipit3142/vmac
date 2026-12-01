import Foundation

/// Errors shown to the user. Each carries an exit code (see PLAN.md §6) and an optional hint.
public struct VMacError: Error, CustomStringConvertible, LocalizedError, Sendable {
    public enum Kind: Int32, Sendable {
        case usage = 1
        case notFound = 2
        case wrongState = 3
        case guestUnreachable = 4
        case timeout = 5
        case capExceeded = 6
        case storage = 7
        /// The user locked agents out (input mode "user"). HTTP 423.
        case locked = 8
        case virtualization = 10
        case io = 11
    }

    public var kind: Kind
    public var message: String
    public var hint: String?

    public init(_ kind: Kind, _ message: String, hint: String? = nil) {
        self.kind = kind; self.message = message; self.hint = hint
    }

    public var exitCode: Int32 { kind.rawValue }
    /// So `error.localizedDescription` (logs, wrapped errors) shows the message, not "VMacError error 1".
    public var errorDescription: String? { message }
    public var description: String {
        hint.map { "\(message)\nhint: \($0)" } ?? message
    }
}
