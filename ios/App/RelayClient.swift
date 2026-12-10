import Foundation

/// Talks to the optional relay on the home computer (relay/relay.py).
///
/// The app works without it. When it is reachable, it adds what the app can't do
/// while suspended: push updates to the Live Activity, push-to-start when a print
/// begins, and accurate done / failed / paused alerts.
struct RelayClient {
    var address: String   // "192.168.1.20:8787" or a full http:// URL
    var secret: String

    struct Status: Decodable {
        /// The relay has this phone's push tokens.
        var registered: Bool
        var environment: String?
        var job: Job?
        /// The relay's last error talking to the printer, if any.
        var error: String?
    }

    struct Job: Decodable {
        var file: String
        var state: String?
        /// Broadcast channel the relay publishes Live Activity updates on.
        var channel: String?
        /// The relay already sent a push-to-start for this job.
        var pushToStartSent: Bool?
        /// Unix seconds when the relay created the job.
        var started: Double?
    }

    enum RelayError: LocalizedError {
        case badAddress, http(Int)
        var errorDescription: String? {
            switch self {
            case .badAddress: return "Relay address is not valid"
            case .http(401): return "Relay rejected the shared secret"
            case .http(let code): return "Relay returned HTTP \(code)"
            }
        }
    }

    private func url(_ path: String) throws -> URL {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        let base = trimmed.hasPrefix("http") ? trimmed : "http://\(trimmed)"
        guard !trimmed.isEmpty, let url = URL(string: base)?.appendingPathComponent(path) else {
            throw RelayError.badAddress
        }
        return url
    }

    private func send(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: try url(path), timeoutInterval: 4)
        req.httpMethod = method
        if !secret.isEmpty { req.setValue(secret, forHTTPHeaderField: "X-Relay-Secret") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw RelayError.http(code) }
        return data
    }

    func status() async throws -> Status {
        try JSONDecoder().decode(Status.self, from: try await send("status"))
    }

    /// Tells the relay the app is about to start a Live Activity for this file.
    /// The relay creates (or returns) its job and broadcast channel, and won't
    /// send its own push-to-start for it. The app subscribes its activity to the
    /// returned channel so the relay can keep it updated in the background.
    func claim(fileName: String) async throws -> Job {
        let data = try await send("claim", method: "POST", body: ["fileName": fileName])
        return try JSONDecoder().decode(Job.self, from: data)
    }

    func register(_ body: [String: Any]) async throws {
        _ = try await send("register", method: "POST", body: body)
    }
}
