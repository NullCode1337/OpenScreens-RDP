import Foundation

/// What a Mac whose console belongs to someone else offers a viewer that
/// signed in as another account.
public struct VNCAppleSessionChoiceRequest: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// The name of whoever is at the console, as the Mac gives it.
    public let consoleUserName: String?

    public init(host: String, port: UInt16, consoleUserName: String?) {
        self.host = host
        self.port = port
        self.consoleUserName = consoleUserName
    }
}

public enum VNCAppleSessionChoice: Sendable, Equatable {
    /// Share the screen of whoever is at the console.
    case console
    /// Log in as the account that signed in, on a virtual display.
    case ownSession
}

/// Asked only when the Mac offers both kinds of session. Nil ends the
/// attempt, as a refused certificate does.
public typealias VNCAppleSessionChoiceHandler = @Sendable (
    VNCAppleSessionChoiceRequest
) async -> VNCAppleSessionChoice?

/// The session-selection actions an Apple server advertises, by bit.
enum AppleSessionAction {
    /// Ask the user at the console to share it.
    static let requestConsole: UInt8 = 0
    /// Share the console directly.
    static let connectConsole: UInt8 = 1
    /// Log the signed-in account in to a separate session on a virtual
    /// display. The 74-byte request, which carries no credentials, logs in
    /// the account the viewer signed in with; Apple's 202-byte form carries
    /// an encrypted user name and password for another.
    static let virtualDisplay: UInt8 = 2

    /// Whether `mask` offers both the console and a separate session, so
    /// that there is something to choose between.
    static func offersAChoice(_ mask: UInt32) -> Bool {
        console(in: mask) != nil && mask & (1 << virtualDisplay) != 0
    }

    /// What to send for `choice`, or, with no choice, the console: directly
    /// when offered, else by asking for it, else a separate session when
    /// that is all there is. Nil when nothing offered can be sent.
    static func selection(
        offered mask: UInt32,
        choice: VNCAppleSessionChoice?
    ) -> UInt8? {
        let separateSession = mask & (1 << virtualDisplay) != 0
        if choice == .ownSession, separateSession { return virtualDisplay }
        return console(in: mask) ?? (separateSession ? virtualDisplay : nil)
    }

    private static func console(in mask: UInt32) -> UInt8? {
        if mask & (1 << connectConsole) != 0 { return connectConsole }
        if mask & (1 << requestConsole) != 0 { return requestConsole }
        return nil
    }
}
