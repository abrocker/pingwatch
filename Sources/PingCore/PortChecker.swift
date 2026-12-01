import Foundation
import Network

/// A TCP service to check: a host and a port, written as "example.com:22" or "[::1]:22".
public struct PortTarget: Equatable {
    public let host: String
    public let port: Int

    public static let validPorts = 1...65535

    public var name: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Reads "host", "host:2222", "[::1]:22" or a URL such as "ssh://user@host". The port comes from
    /// the address if it has one, else from a known scheme, else from `defaultPort`.
    /// Nil without a usable host or port.
    public static func parse(_ input: String, defaultPort: Int?) -> PortTarget? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var schemePort: Int?
        if let separator = text.range(of: "://") {
            schemePort = PortService.port(forScheme: String(text[..<separator.lowerBound]))
            text = String(text[separator.upperBound...])
        }
        if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }

        var host = text
        var written: String?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                written = String(rest.dropFirst())
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            // More than one colon without brackets is a bare IPv6 address.
            host = String(text[..<colon])
            written = String(text[text.index(after: colon)...])
        }
        while host.hasSuffix(".") { host.removeLast() }

        let port: Int?
        if let written {
            port = Int(written)
        } else {
            port = schemePort ?? defaultPort
        }
        guard HostName.isValid(host), let port, validPorts.contains(port) else { return nil }
        return PortTarget(host: host, port: port)
    }
}

/// Names of well-known TCP services.
public enum PortService {
    /// The services offered when choosing a port, in this order.
    public static let common: [(name: String, port: Int)] = [
        ("SSH", 22), ("FTP", 21), ("HTTP", 80), ("HTTPS", 443), ("SMTP", 25), ("SMTP Submission", 587),
        ("IMAPS", 993), ("DNS", 53), ("SMB", 445), ("RDP", 3389), ("VNC", 5900), ("MySQL", 3306),
        ("PostgreSQL", 5432), ("MQTT", 1883),
    ]

    private static let others: [Int: String] = [
        23: "Telnet", 110: "POP3", 143: "IMAP", 465: "SMTPS", 995: "POP3S", 8080: "HTTP", 8443: "HTTPS",
    ]

    public static func name(for port: Int) -> String? {
        common.first { $0.port == port }?.name ?? others[port]
    }

    static func port(forScheme scheme: String) -> Int? {
        let ports = [
            "ssh": 22, "sftp": 22, "ftp": 21, "ftps": 990, "telnet": 23, "smtp": 25, "http": 80, "https": 443,
            "pop3": 110, "imap": 143, "imaps": 993, "smb": 445, "rdp": 3389, "vnc": 5900, "mysql": 3306,
            "postgresql": 5432, "mqtt": 1883,
        ]
        return ports[scheme.lowercased()]
    }
}

public struct PortResult: Equatable {
    public let port: Int
    /// Time until the connection was established, including the DNS lookup. Nil if it failed.
    public let latencyMs: Double?
    public let error: String?

    public init(port: Int, latencyMs: Double?, error: String?) {
        self.port = port
        self.latencyMs = latencyMs
        self.error = error
    }

    public var isOpen: Bool { latencyMs != nil }

    /// "Port 22 offen", or why the connection failed, e.g. "Verbindung abgelehnt".
    public var summary: String {
        guard isOpen else { return error ?? String(localized: "Keine Antwort") }
        // The port goes in as text, so it is not formatted like a number ("3.389").
        return String(localized: "Port \(String(port)) offen")
    }
}

public enum PortChecker {
    /// Opens a TCP connection once and closes it again right away. Nothing is sent, so this works for
    /// any TCP service (SSH, FTP, mail, databases …) and shows whether it accepts connections.
    public static func check(host: String, port: Int, timeout: TimeInterval = 5) async -> PortResult {
        guard HostName.isValid(host), PortTarget.validPorts.contains(port),
              let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return PortResult(port: port, latencyMs: nil, error: String(localized: "Ungültige Adresse"))
        }
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        let attempt = ConnectionAttempt(connection, port: port)
        return await withTaskCancellationHandler {
            await attempt.run(timeout: timeout)
        } onCancel: {
            connection.cancel()
        }
    }
}

/// One connection attempt. All state is touched on `queue` only, which makes sure
/// the result is delivered exactly once.
private final class ConnectionAttempt: @unchecked Sendable {
    private let connection: NWConnection
    private let port: Int
    private let queue = DispatchQueue(label: "pingwatch.port-check")
    private var continuation: CheckedContinuation<PortResult, Never>?

    init(_ connection: NWConnection, port: Int) {
        self.connection = connection
        self.port = port
    }

    func run(timeout: TimeInterval) async -> PortResult {
        await withCheckedContinuation { continuation in
            queue.async { self.start(continuation, timeout: timeout) }
        }
    }

    private func start(_ continuation: CheckedContinuation<PortResult, Never>, timeout: TimeInterval) {
        self.continuation = continuation
        // Cancelled before it could start: a cancelled connection no longer reports its state.
        if case .cancelled = connection.state { return fail(String(localized: "Verbindung abgebrochen")) }
        let started = DispatchTime.now().uptimeNanoseconds
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                self.finish(PortResult(port: self.port, latencyMs: elapsed, error: nil))
            // "waiting" is how a refused connection or a failed lookup shows up; the framework would
            // keep retrying, but one check is one attempt.
            case .waiting(let error), .failed(let error):
                self.fail(self.describe(error))
            case .cancelled:
                self.fail(String(localized: "Verbindung abgebrochen"))
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.fail(String(localized: "Zeitüberschreitung"))
        }
    }

    private func fail(_ error: String) {
        finish(PortResult(port: port, latencyMs: nil, error: error))
    }

    private func finish(_ result: PortResult) {
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: result)
    }

    private func describe(_ error: NWError) -> String {
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return String(localized: "Kein Zugriff aufs lokale Netzwerk")
        }
        switch error {
        case .dns:
            return String(localized: "Host nicht gefunden")
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return String(localized: "Verbindung abgelehnt")
            case .ETIMEDOUT: return String(localized: "Zeitüberschreitung")
            case .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH: return String(localized: "Host nicht erreichbar")
            case .ENETDOWN: return String(localized: "Kein Netzwerk")
            case .ECONNRESET, .ECONNABORTED: return String(localized: "Verbindung abgebrochen")
            default: return error.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }
}
