import Foundation
import Darwin

/// Persists only processes that Vital itself paused (`SIGSTOP`), keyed by `ProcessKey(pid, start)`,
/// so Vital can safely resume them on normal quit or recover after an unexpected crash.
public final class PauseRegistry {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var key: ProcessKey
        public var name: String
        public var pausedAt: Date
        public var id: ProcessKey { key }
        public init(key: ProcessKey, name: String, pausedAt: Date = Date()) {
            self.key = key; self.name = name; self.pausedAt = pausedAt
        }
    }

    private let url: URL
    private let lock = NSLock()
    private var entries: [ProcessKey: Entry] = [:]

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Vital/paused-processes.json")
    }

    public init(url: URL = PauseRegistry.defaultURL) {
        self.url = url
        load()
    }

    public func all(pruningDeadUsing control: ProcessControl? = nil) -> [Entry] {
        lock.lock()
        var list = Array(entries.values)
        lock.unlock()
        if let control {
            let dead = list.filter { !control.isAlive($0.key) }
            for d in dead { remove(d.key) }
            list = list.filter { control.isAlive($0.key) }
        }
        return list.sorted { $0.pausedAt < $1.pausedAt }
    }

    public func contains(_ key: ProcessKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[key] != nil
    }

    @discardableResult
    public func record(key: ProcessKey, name: String, at now: Date = Date()) -> Bool {
        lock.lock()
        let prev = entries
        entries[key] = Entry(key: key, name: name, pausedAt: now)
        let snapshot = Array(entries.values)
        lock.unlock()
        if save(snapshot) { return true }
        lock.lock(); entries = prev; lock.unlock()
        return false
    }

    public func remove(_ key: ProcessKey) {
        lock.lock()
        entries.removeValue(forKey: key)
        let snapshot = Array(entries.values)
        lock.unlock()
        _ = save(snapshot)
    }

    /// Resumes every live process still matching its exact `ProcessKey`. Retains any entry where SIGCONT failed.
    @discardableResult
    public func resumeAll(control: ProcessControl = SystemProcessControl()) -> Int {
        let list = all()
        var resumed = 0
        for e in list {
            if !control.isAlive(e.key) {
                remove(e.key)
            } else if control.signal(e.key.pid, SIGCONT) == 0 {
                resumed += 1
                remove(e.key)
            }
        }
        return resumed
    }

    private func load() {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        lock.lock()
        entries = Dictionary(uniqueKeysWithValues: list.map { ($0.key, $0) })
        lock.unlock()
    }

    @discardableResult
    private func save(_ list: [Entry]) -> Bool {
        let fm = FileManager.default
        if list.isEmpty {
            try? fm.removeItem(at: url)
            return true
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(list)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

public extension ProcessActions {
    /// Pauses a single non-protected worker process (`SIGSTOP`). Persists ownership BEFORE signaling
    /// and revalidates `ProcessKey` right before signaling, rolling back if the signal fails.
    func pause(_ row: ProcessRow, registry: PauseRegistry) -> ActionOutcome {
        guard !Protection.isProtected(pid: row.pid, name: row.name) else { return .protected }
        let sys = SystemProcessControl()
        guard sys.isAlive(row.key) else { return .gone }
        guard registry.record(key: row.key, name: row.name) else { return .denied }
        // Revalidate exact PID+start after disk I/O to eliminate PID-reuse window.
        guard sys.isAlive(row.key) else { registry.remove(row.key); return .gone }
        let rc = kill(row.pid, SIGSTOP)
        if rc != 0 {
            let err = errno
            registry.remove(row.key)
            return err == EPERM ? .denied : .gone
        }
        return .gone
    }

    /// Resumes a Vital-paused process (`SIGCONT`) only if its exact `ProcessKey` is still alive.
    /// Retains the registry entry if SIGCONT fails with EPERM so recovery is never lost.
    func resume(_ key: ProcessKey, registry: PauseRegistry) -> ActionOutcome {
        guard registry.contains(key) else { return .gone }
        let sys = SystemProcessControl()
        guard sys.isAlive(key) else { registry.remove(key); return .gone }
        let rc = kill(key.pid, SIGCONT)
        if rc != 0 {
            if errno == EPERM { return .denied }
            registry.remove(key)
            return .gone
        }
        registry.remove(key)
        return .gone
    }
}
