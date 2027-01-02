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
public enum OllamaClient {
    private static let baseURL = URL(string: "http://127.0.0.1:11434")!

    private struct PSResponse: Decodable {
        struct Model: Decodable {
            let name: String
            let size: UInt64?
            let size_vram: UInt64?
        }
        let models: [Model]?
    }

    public static func loadedModels() async -> [OllamaModel] {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/ps"))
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
        var req = URLRequest(url: baseURL.appendingPathComponent("api/generate"))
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
