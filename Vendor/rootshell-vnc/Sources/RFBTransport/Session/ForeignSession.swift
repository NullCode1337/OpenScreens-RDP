import Foundation
import RFBProtocol

/// A remote-desktop protocol other than RFB, which a ``TransportSession``
/// runs in place of its own handshake and message loop.
///
/// Whoever consumes the session sees what it always sees: ``SessionEvent``s
/// with framebuffer rectangles, cursor shapes and clipboard text. The driver
/// turns the other protocol into those, and input and the clipboard back
/// into it, so a session, its canvas and its input code work the same over
/// either protocol.
public protocol ForeignSessionDriver: AnyObject, Sendable {
    /// Connects, signs in and starts the session, returning once it is up.
    /// Until the session ends, what happens in it goes to `emit`, in order;
    /// the last event is `.disconnected`.
    func start(emit: @escaping @Sendable (SessionEvent) -> Void) async throws

    /// Key and pointer events, in the order they happened.
    func send(_ events: [ClientInputEvent]) async throws

    func scroll(_ event: AppleScrollEvent) async throws

    func sendClipboard(_ content: ClipboardContent) async throws

    /// Asks for a desktop of this size. Before ``start(emit:)`` this is the
    /// size to connect with.
    ///
    /// - Parameter scalePercent: How much larger than at 100% the other
    ///   computer is to draw what is on the desktop, where it can; `nil`
    ///   leaves that to the driver.
    func requestDesktopSize(width: UInt16, height: UInt16, scalePercent: Int?) async throws

    /// The consumer has applied the last framebuffer update and can take
    /// the next.
    func updateApplied() async throws

    /// What the handshake settled, once the session is up.
    var handshake: TransportHandshakeInfo? { get }

    /// Traffic so far.
    var statistics: TransportStatistics? { get }

    /// Ends the session. Idempotent.
    func stop() async
}

/// What a driver is given to connect with.
public struct ForeignSessionContext: Sendable {
    public let host: String
    public let port: UInt16
    public let username: String?
    public let password: String
    /// The pixel format framebuffer rectangles are to be in.
    public let pixelFormat: PixelFormat
    /// Asked about a certificate nobody the system trusts has signed.
    public let certificateValidationHandler: VNCCertificateValidationHandler?
    /// Opens a connected byte stream to the server: a direct TCP connection,
    /// or the host's tunnel. A driver may open more than one, one after
    /// another, while it finds what the server takes.
    public let openConnection: @Sendable () async throws -> any RFBConnection

    public init(
        host: String,
        port: UInt16,
        username: String?,
        password: String,
        pixelFormat: PixelFormat,
        certificateValidationHandler: VNCCertificateValidationHandler?,
        openConnection: @escaping @Sendable () async throws -> any RFBConnection
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.pixelFormat = pixelFormat
        self.certificateValidationHandler = certificateValidationHandler
        self.openConnection = openConnection
    }
}

/// Makes the driver for one connection attempt.
public typealias ForeignSessionFactory = @Sendable (ForeignSessionContext) -> any ForeignSessionDriver

extension TransportHandshakeInfo {
    /// What the handshake of a protocol other than RFB comes to, in the
    /// terms the session reports.
    public static func foreign(contentEncryption: VNCContentEncryption) -> TransportHandshakeInfo {
        TransportHandshakeInfo(
            serverReportedVersion: nil,
            negotiatedVersion: nil,
            offeredSecurityTypes: [],
            selectedSecurityType: nil,
            contentEncryption: contentEncryption,
            appleServerCapabilities: nil,
            usesAppleKeyEvents: false)
    }
}

extension TransportStatistics {
    /// The traffic of a protocol other than RFB, which has no media stream.
    public static func foreign(
        bytesReceived: UInt64,
        updates: UInt64,
        rectangles: UInt64,
        bytesSent: UInt64,
        recentBitrateKbps: Double?,
        recentInterval: TimeInterval?,
        connectionUptime: TimeInterval?
    ) -> TransportStatistics {
        TransportStatistics(
            isHighPerformanceMode: false,
            mediaBytesReceived: 0,
            mediaPacketsReceived: 0,
            audioPacketsReceived: 0,
            packetsLostCumulative: 0,
            bandwidthEstimateKbps: nil,
            throughputKbps: nil,
            queueDelayMilliseconds: nil,
            oneWayRelativeDelayMilliseconds: nil,
            videoSourceCount: 0,
            framebufferBytesReceived: bytesReceived,
            framebufferUpdateCount: updates,
            framebufferRectCount: rectangles,
            encodingUsage: [],
            recentInterval: recentInterval,
            recentBitrateKbps: recentBitrateKbps,
            recentPacketLossPercent: nil,
            secondsSinceControlChannelByte: nil,
            controlChannelBytesReceived: bytesReceived,
            secondsSinceControlChannelSend: nil,
            controlChannelBytesSent: bytesSent,
            secondsSinceVideoRTPPacket: nil,
            connectionUptime: connectionUptime)
    }
}
