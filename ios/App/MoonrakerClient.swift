import Foundation

/// Minimal Moonraker HTTP client for the Snapmaker U1 (Klipper + Moonraker, port 7125).
/// The relay has the same logic in Python; keep them in step.
struct MoonrakerClient {
    var host: String          // e.g. "192.168.1.50" or "192.168.1.50:7125"
    var apiKey: String? = nil // only if moonraker.conf has [authorization] with API keys
    /// Use layer count instead of the reported percentage (some U1 owners find % inaccurate).
    var useLayerProgress = false

    /// Reports say the U1 serves Moonraker on port 80 in LAN mode; stock Moonraker uses 7125.
    /// With no port given we try 80, then 7125, and remember which worked.
    private var candidateBases: [URL] {
        if host.contains(":") { return [URL(string: "http://\(host)")].compactMap { $0 } }
        var ports = [80, 7125]
        if let known = PortMemory.shared.preferred(for: host) { ports = [known] + ports.filter { $0 != known } }
        return ports.compactMap { URL(string: "http://\(host):\($0)") }
    }

    struct Snapshot {
        var state: String
        var fileName: String
        var progress: Double
        var elapsed: Int
        var etaUnix: Double?
        var nozzleTemp: Double
        var nozzleTarget: Double
        var bedTemp: Double
        var bedTarget: Double
        var currentLayer: Int?
        var totalLayers: Int?
        var activeTool: Int?
        var message: String?
        var fetchedAt = Date()

        var isActive: Bool { state == "printing" || state == "paused" }
        var isFinished: Bool { ["complete", "cancelled", "error"].contains(state) }

        var contentState: PrintActivityAttributes.ContentState {
            .init(progress: progress, state: state, elapsed: elapsed, etaUnix: etaUnix,
                  nozzleTemp: nozzleTemp, nozzleTarget: nozzleTarget,
                  bedTemp: bedTemp, bedTarget: bedTarget,
                  currentLayer: currentLayer, totalLayers: totalLayers,
                  activeTool: activeTool, message: message,
                  updatedUnix: fetchedAt.timeIntervalSince1970)
        }
    }

    enum ClientError: LocalizedError {
        case badHost, http(Int), unauthorized
        var errorDescription: String? {
            switch self {
            case .badHost: return "Printer address is not valid."
            case .unauthorized: return "Printer refused the request (401). Add your network to trusted_clients in moonraker.conf."
            case .http(let code): return "Printer returned HTTP \(code)."
            }
        }
    }

    // Objects to query. Unknown objects (e.g. extruder3 on a single-tool printer) are ignored by Klipper.
    private static let objects = [
        "print_stats", "virtual_sdcard", "display_status", "toolhead", "heater_bed",
        "extruder", "extruder1", "extruder2", "extruder3", "webhooks",
    ]

    func fetch() async throws -> Snapshot {
        let json = try await get("/printer/objects/query?" + Self.objects.joined(separator: "&"))
        let status = ((json["result"] as? [String: Any])?["status"] as? [String: Any]) ?? [:]
        func obj(_ k: String) -> [String: Any] { status[k] as? [String: Any] ?? [:] }

        let ps = obj("print_stats")
        let state = ps["state"] as? String ?? "standby"
        let fileName = ps["filename"] as? String ?? ""
        let elapsed = Int((ps["print_duration"] as? Double) ?? 0)
        let info = ps["info"] as? [String: Any] ?? [:]

        // display_status.progress honors slicer M73 progress; fall back to file position.
        var progress = (obj("display_status")["progress"] as? Double) ?? 0
        if progress <= 0 { progress = (obj("virtual_sdcard")["progress"] as? Double) ?? 0 }
        if useLayerProgress, let cur = info["current_layer"] as? Int, let total = info["total_layer"] as? Int, total > 0 {
            progress = Double(cur) / Double(total)
        }

        // Active tool: toolhead.extruder is "extruder", "extruder1", ...
        let activeName = obj("toolhead")["extruder"] as? String ?? "extruder"
        let ext = obj(activeName)
        let toolIndex = Int(activeName.replacingOccurrences(of: "extruder", with: "")) ?? 0

        let bed = obj("heater_bed")

        // ETA: prefer slicer estimate (file metadata), else extrapolate from progress.
        var remaining: Double?
        if !fileName.isEmpty, let est = await MetadataCache.shared.estimatedTime(for: fileName, client: self), est > 0 {
            remaining = max(est - Double(elapsed), 0)
        } else if progress > 0.03, elapsed > 60 {
            remaining = Double(elapsed) / progress - Double(elapsed)
        }
        let eta = (state == "printing" || state == "paused") ? remaining.map { Date().timeIntervalSince1970 + $0 } : nil

        let message = (ps["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        return Snapshot(
            state: state,
            fileName: fileName,
            progress: state == "complete" ? 1 : min(max(progress, 0), 1),
            elapsed: elapsed,
            etaUnix: eta,
            nozzleTemp: ext["temperature"] as? Double ?? 0,
            nozzleTarget: ext["target"] as? Double ?? 0,
            bedTemp: bed["temperature"] as? Double ?? 0,
            bedTarget: bed["target"] as? Double ?? 0,
            currentLayer: info["current_layer"] as? Int,
            totalLayers: info["total_layer"] as? Int,
            activeTool: toolIndex + 1,
            message: message
        )
    }

    fileprivate func fileEstimatedTime(_ fileName: String) async -> Double? {
        let encoded = fileName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileName
        guard let json = try? await get("/server/files/metadata?filename=\(encoded)") else { return nil }
        return (json["result"] as? [String: Any])?["estimated_time"] as? Double
    }

    private func get(_ path: String) async throws -> [String: Any] {
        let bases = candidateBases
        guard !bases.isEmpty else { throw ClientError.badHost }
        var lastError: Error = ClientError.badHost
        for base in bases {
            guard let url = URL(string: path, relativeTo: base) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 5)
            if let apiKey, !apiKey.isEmpty { req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 || code == 403 { throw ClientError.unauthorized }
                guard code == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw ClientError.http(code)
                }
                if let port = base.port { PortMemory.shared.remember(port, for: host) }
                return json
            } catch ClientError.unauthorized {
                throw ClientError.unauthorized
            } catch {
                lastError = error   // try the next port
            }
        }
        throw lastError
    }
}

/// Remembers which port answered for a host so we don't probe every poll.
final class PortMemory: @unchecked Sendable {
    static let shared = PortMemory()
    private let lock = NSLock()
    private var ports: [String: Int] = [:]
    func preferred(for host: String) -> Int? { lock.lock(); defer { lock.unlock() }; return ports[host] }
    func remember(_ port: Int, for host: String) { lock.lock(); ports[host] = port; lock.unlock() }
}

/// Caches slicer estimates so we only hit /server/files/metadata once per file.
actor MetadataCache {
    static let shared = MetadataCache()
    private var cache: [String: Double] = [:]

    func estimatedTime(for file: String, client: MoonrakerClient) async -> Double? {
        if let v = cache[file] { return v }
        let v = await client.fileEstimatedTime(file)
        if let v { cache[file] = v }
        return v
    }
}
