import Foundation

/// Loaded model reported by a local Ollama daemon on `127.0.0.1:11434`.
public struct OllamaModel: Identifiable, Codable, Equatable, Sendable {
    public var name: String
    public var sizeBytes: UInt64
    public var sizeVRAMBytes: UInt64
    public var id: String { name }
    public init(name: String, sizeBytes: UInt64, sizeVRAMBytes: UInt64) {
        self.name = name; self.sizeBytes = sizeBytes; self.sizeVRAMBytes = sizeVRAMBytes
    }
}

/// Minimal loopback-only client for inspecting and unloading Ollama models from RAM without quitting Ollama.
/// Respects `OLLAMA_HOST` when it points to a local loopback address (`127.0.0.1`, `localhost`, `::1`).
public enum OllamaClient {
    public static func resolvedBaseURL(envHost: String? = ProcessInfo.processInfo.environment["OLLAMA_HOST"]) -> URL {
        let fallback = URL(string: "http://127.0.0.1:11434")!
        guard let raw = envHost?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        let normalized: String
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            normalized = raw
        } else if raw.hasPrefix(":") {
            normalized = "http://127.0.0.1" + raw
        } else {
            normalized = "http://" + raw
        }
        guard let comps = URLComponents(string: normalized),
              let host = comps.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host),
              let url = comps.url else {
            return fallback
        }
        return url
    }

    private struct PSResponse: Decodable {
        struct Model: Decodable {
            let name: String
            let size: UInt64?
            let size_vram: UInt64?
        }
        let models: [Model]?
    }

    public static func loadedModels() async -> [OllamaModel] {
        var req = URLRequest(url: resolvedBaseURL().appendingPathComponent("api/ps"))
        req.timeoutInterval = 1.5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            let decoded = try JSONDecoder().decode(PSResponse.self, from: data)
            return (decoded.models ?? []).map {
                OllamaModel(name: $0.name, sizeBytes: $0.size ?? 0, sizeVRAMBytes: $0.size_vram ?? $0.size ?? 0)
            }
        } catch {
            return []
        }
    }

    /// Tells Ollama to evict `modelName` from unified memory immediately (`keep_alive: 0`).
    public static func unload(modelName: String) async -> Bool {
        var req = URLRequest(url: resolvedBaseURL().appendingPathComponent("api/generate"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": modelName, "keep_alive": 0]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        req.httpBody = data
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}

/// Minimal loopback-only client for inspecting and unloading LM Studio models without quitting LM Studio.
/// Uses the local LM Studio HTTP API (`127.0.0.1:1234/api/v0/models`) or `lms ps --json` to list loaded models,
/// and `lms unload <id>` to evict a model from unified memory.
public enum LMStudioClient {
    public static func resolvedBaseURL(envHost: String? = ProcessInfo.processInfo.environment["LMSTUDIO_HOST"]) -> URL {
        let fallback = URL(string: "http://127.0.0.1:1234")!
        guard let raw = envHost?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        let normalized: String
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            normalized = raw
        } else if raw.hasPrefix(":") {
            normalized = "http://127.0.0.1" + raw
        } else {
            normalized = "http://" + raw
        }
        guard let comps = URLComponents(string: normalized),
              let host = comps.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host),
              let url = comps.url else {
            return fallback
        }
        return url
    }

    public static func findCLI(home: String = NSHomeDirectory()) -> String? {
        let fm = FileManager.default
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = [home + "/.lmstudio/bin", "/opt/homebrew/bin", "/usr/local/bin"] + envPaths
        for dir in candidates {
            let p = (dir as NSString).appendingPathComponent("lms")
            if fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    private struct ModelsResponse: Decodable {
        struct Model: Decodable {
            let id: String
            let state: String?
        }
        let data: [Model]?
    }

    private struct PSItem: Decodable {
        let identifier: String?
        let modelKey: String?
        let path: String?
        let sizeBytes: UInt64?
    }

    public static func loadedModels() async -> [OllamaModel] {
        // 1. Prefer local HTTP API when LM Studio's server is running (zero subprocess spawn).
        var req = URLRequest(url: resolvedBaseURL().appendingPathComponent("api/v0/models"))
        req.timeoutInterval = 1.5
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let decoded = try? JSONDecoder().decode(ModelsResponse.self, from: data) {
            let loaded = (decoded.data ?? []).filter { $0.state == "loaded" }
            if !loaded.isEmpty {
                return loaded.map { OllamaModel(name: $0.id, sizeBytes: 0, sizeVRAMBytes: 0) }
            }
        }
        // 2. Fallback to `lms ps --json` (works even when LM Studio's HTTP server isn't toggled on).
        guard let cli = findCLI() else { return [] }
        return await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["ps", "--json"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0,
                      let items = try? JSONDecoder().decode([PSItem].self, from: data) else { return [] }
                return items.compactMap { item -> OllamaModel? in
                    guard let name = item.identifier ?? item.modelKey ?? item.path, !name.isEmpty else { return nil }
                    let sz = item.sizeBytes ?? 0
                    return OllamaModel(name: name, sizeBytes: sz, sizeVRAMBytes: sz)
                }
            } catch {
                return []
            }
        }.value
    }

    public static func unload(modelName: String) async -> Bool {
        guard let cli = findCLI() else { return false }
        return await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["unload", modelName]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                return p.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }
}
