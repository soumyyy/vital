import Foundation
import Darwin

public enum ProcessMath {
    /// CPU in cores (1.0 = one core) from cumulative CPU nanoseconds over a wall-clock interval.
    public static func cpuCores(prevNs: UInt64, curNs: UInt64, wallNs: UInt64) -> Double {
        guard wallNs > 0, curNs >= prevNs else { return 0 }
        return Double(curNs - prevNs) / Double(wallNs)
    }

    /// Events per second from a cumulative counter (idle wake-ups). 0 if the counter went backwards.
    public static func perSecond(prev: UInt64, cur: UInt64, wallNs: UInt64) -> Double {
        guard wallNs > 0, cur >= prev else { return 0 }
        return Double(cur - prev) / (Double(wallNs) / 1_000_000_000)
    }

    /// Watts from cumulative nanojoules over a wall-clock interval (nJ per ns is exactly W).
    public static func watts(prevNJ: UInt64, curNJ: UInt64, wallNs: UInt64) -> Double? {
        guard wallNs > 0, curNJ >= prevNJ else { return nil }
        return Double(curNJ - prevNJ) / Double(wallNs)
    }
}

public struct ProcessSample: Sendable {
    public var rows: [ProcessRow]
    public var unreadableCount: Int
}

public final class ProcessSampler {
    private struct Prev { var cpuNs: UInt64; var energyNJ: UInt64; var wakeups: UInt64; var read: UInt64; var written: UInt64 }
    private struct Info { var name: String; var path: String; var scriptHint: String? }

    private var previous: [ProcessKey: Prev] = [:]
    private var infoCache: [ProcessKey: Info] = [:]
    private var lastTime: UInt64?
    private let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return tb
    }()
    private typealias RespFn = @convention(c) (pid_t) -> pid_t
    private let responsible: RespFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: RespFn.self)
    }()

    public init() {}

    public func reset() { previous.removeAll(); lastTime = nil }

    private func nanos(_ abs: UInt64) -> UInt64 { abs * UInt64(timebase.numer) / UInt64(timebase.denom) }

    public func sample() -> ProcessSample {
        let now = mach_absolute_time()
        let wallNs = lastTime.map { nanos(now &- $0) } ?? 0
        lastTime = now

        var pids = [pid_t](repeating: 0, count: 4096)
        // proc_listallpids returns the number of pids written (not bytes), unlike proc_listpids.
        let count = max(0, min(pids.count, Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))))

        var rows: [ProcessRow] = []
        var unreadable = 0
        var nextPrev: [ProcessKey: Prev] = [:]
        var liveKeys = Set<ProcessKey>()

        for pid in pids.prefix(count) where pid > 0 {
            var ri = rusage_info_current()
            let rc = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                }
            }
            guard rc == 0 else { unreadable += 1; continue }

            let key = ProcessKey(pid: pid, start: ri.ri_proc_start_abstime)
            liveKeys.insert(key)
            let cpuNs = nanos(ri.ri_user_time &+ ri.ri_system_time)
            let energy = ri.ri_energy_nj
            nextPrev[key] = Prev(cpuNs: cpuNs, energyNJ: energy, wakeups: ri.ri_pkg_idle_wkups,
                                  read: ri.ri_diskio_bytesread, written: ri.ri_diskio_byteswritten)

            let info: Info
            if let cached = infoCache[key] { info = cached } else {
                let path = Self.path(pid)
                let name = path.isEmpty ? Self.name(pid) : (path as NSString).lastPathComponent
                let hint = Self.isScriptInterpreter(name) ? Self.scriptHint(for: pid) : nil
                info = Info(name: name, path: path, scriptHint: hint)
                infoCache[key] = info
            }

            var cpu = 0.0
            var watts: Double?
            var wake = 0.0
            var readRate = 0.0, writeRate = 0.0
            if let p = previous[key] {
                cpu = ProcessMath.cpuCores(prevNs: p.cpuNs, curNs: cpuNs, wallNs: wallNs)
                watts = ProcessMath.watts(prevNJ: p.energyNJ, curNJ: energy, wallNs: wallNs)
                wake = ProcessMath.perSecond(prev: p.wakeups, cur: ri.ri_pkg_idle_wkups, wallNs: wallNs)
                readRate = ProcessMath.perSecond(prev: p.read, cur: ri.ri_diskio_bytesread, wallNs: wallNs)
                writeRate = ProcessMath.perSecond(prev: p.written, cur: ri.ri_diskio_byteswritten, wallNs: wallNs)
            }
            var resp: Int32?
            if let r = responsible?(pid), r > 0, r != pid { resp = r }
            let lineage = Self.lineage(pid)
            rows.append(ProcessRow(key: key, name: info.name, path: info.path, responsiblePid: resp,
                                   cpuCores: cpu, footprintBytes: ri.ri_phys_footprint, watts: watts, wakeupsPerSec: wake,
                                   diskReadBytesPerSec: readRate, diskWriteBytesPerSec: writeRate,
                                   diskWrittenTotal: ri.ri_diskio_byteswritten, lineage: lineage, scriptHint: info.scriptHint))
        }
        previous = nextPrev
        infoCache = infoCache.filter { liveKeys.contains($0.key) }
        return ProcessSample(rows: rows, unreadableCount: unreadable)
    }

    private static func path(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : ""
    }

    private static func name(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 64)
        proc_name(pid, &buf, UInt32(buf.count))
        return String(cString: buf)
    }

    public static func isScriptInterpreter(_ name: String) -> Bool {
        let lower = name.lowercased()
        if ["node", "nodejs", "bun", "deno", "npx", "tsx", "python", "python3", "uv", "ruby"].contains(lower) {
            return true
        }
        return lower.hasPrefix("python3.") || lower.hasPrefix("python2.")
    }

    /// Reads `KERN_PROCARGS2` once for an interpreter PID and returns ONLY a sanitized script or package name
    /// (e.g. `@google/gemini-cli`, `vitest`, `mlx_lm`, `comfyui`). Never returns raw arguments or secrets.
    public static func scriptHint(for pid: pid_t) -> String? {
        guard let argv = readArgvPrefix(for: pid, limit: 8) else { return nil }
        return Self.extractScriptHint(fromArgv: argv)
    }

    /// Reads the first `limit` argv tokens via `KERN_PROCARGS2` for internal classification only (never stored or displayed).
    static func readArgvPrefix(for pid: pid_t, limit: Int = 12) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size, size <= 262_144 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 1 else { return nil }

        // Skip argc (4 bytes), exec_path, and trailing NUL padding before argv[0].
        var idx = MemoryLayout<Int32>.size
        while idx < size && buf[idx] != 0 { idx += 1 }
        while idx < size && buf[idx] == 0 { idx += 1 }

        var argv: [String] = []
        let cap = min(Int(argc), limit)
        while idx < size && argv.count < cap {
            let start = idx
            while idx < size && buf[idx] != 0 { idx += 1 }
            if let s = String(bytes: buf[start..<idx], encoding: .utf8) {
                argv.append(s)
            }
            idx += 1
        }
        return argv
    }

    /// Pure parser for `argv` (including `argv[0]`) that extracts only a safe package/module/script identifier.
    public static func extractScriptHint(fromArgv argv: [String]) -> String? {
        guard argv.count > 1 else { return nil }
        let genericFiles: Set<String> = ["index", "main", "cli", "server", "app", "run", "entry", "start", "bin", "dist", "build", "src", "lib", "out"]

        var i = 1
        while i < argv.count {
            let arg = argv[i]
            if arg == "-m" || arg == "--module" {
                if i + 1 < argv.count {
                    let mod = argv[i + 1].split(separator: ".").first.map(String.init) ?? argv[i + 1]
                    if let clean = sanitizeHint(mod) { return clean }
                }
                i += 2
                continue
            }
            // Skip flags and flag values (`-e "..."`, `--max-old-space-size=...`, `-c "..."`).
            if arg == "-e" || arg == "-c" || arg == "--eval" || arg == "-r" || arg == "--require" || arg == "--loader" || arg == "--import" {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            // Found first positional script/package token.
            if let extracted = extractTokenIdentity(arg, genericFiles: genericFiles) {
                return extracted
            }
            i += 1
        }
        return nil
    }

    private static func extractTokenIdentity(_ raw: String, genericFiles: Set<String>) -> String? {
        // Strip query/version suffixes like `@modelcontextprotocol/server-github@1.2.3`
        let comps = raw.split(separator: "/").map(String.init)
        if let nmIdx = comps.lastIndex(of: "node_modules"), nmIdx + 1 < comps.count {
            let next = comps[nmIdx + 1]
            if next == ".bin", nmIdx + 2 < comps.count {
                return sanitizeHint(comps[nmIdx + 2])
            }
            if next.hasPrefix("@"), nmIdx + 2 < comps.count {
                return sanitizeHint("\(next)/\(comps[nmIdx + 2])")
            }
            return sanitizeHint(next)
        }
        // Scoped package passed directly (e.g. `npx @modelcontextprotocol/server-filesystem`)
        if raw.hasPrefix("@"), comps.count >= 2 {
            let pkg = comps[1].split(separator: "@").first.map(String.init) ?? comps[1]
            return sanitizeHint("\(comps[0])/\(pkg)")
        }
        guard let last = comps.last else { return nil }
        let stem = stripScriptExtension(last)
        if genericFiles.contains(stem.lowercased()) {
            // Walk up past generic dirs (`dist`, `bin`, `src`, `lib`) to find the real project/package name.
            for dir in comps.dropLast().reversed() {
                let dLower = dir.lowercased()
                if !genericFiles.contains(dLower) && !dLower.isEmpty {
                    return sanitizeHint(dir)
                }
            }
        }
        return sanitizeHint(stem)
    }

    private static func stripScriptExtension(_ name: String) -> String {
        for ext in [".mjs", ".cjs", ".js", ".ts", ".mts", ".cts", ".py", ".rb", ".sh"] {
            if name.lowercased().hasSuffix(ext) {
                return String(name.dropLast(ext.count))
            }
        }
        return name
    }

    private static func sanitizeHint(_ raw: String) -> String? {
        let stripped = raw.split(separator: "=").first.map(String.init) ?? raw
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@/_.-")
        let clean = String(stripped.unicodeScalars.filter { allowed.contains($0) }).prefix(64)
        let s = String(clean).trimmingCharacters(in: CharacterSet(charactersIn: "./-_"))
        return s.isEmpty ? nil : s
    }

    /// Ultra-lightweight parent snapshot for closed-panel leftover tracking (no paths, args, or rusage deltas).
    public static func sampleParentEntries() -> [(key: ProcessKey, ppid: Int32, name: String, uid: UInt32)] {
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = max(0, min(pids.count, Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))))
        var out: [(key: ProcessKey, ppid: Int32, name: String, uid: UInt32)] = []
        out.reserveCapacity(count)
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        for pid in pids.prefix(count) where pid > 0 {
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expected) == expected else { continue }
            var ri = rusage_info_current()
            let rc = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                }
            }
            guard rc == 0 else { continue }
            let n = withUnsafePointer(to: bsd.pbi_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
            }
            out.append((ProcessKey(pid: pid, start: ri.ri_proc_start_abstime), Int32(bsd.pbi_ppid), n, bsd.pbi_uid))
        }
        return out
    }

    private static func lineage(_ pid: pid_t) -> ProcessLineage? {
        var bsd = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expected)
        guard rc == expected else { return nil }
        let startSec = TimeInterval(bsd.pbi_start_tvsec) + TimeInterval(bsd.pbi_start_tvusec) / 1_000_000
        let startedAt = startSec > 0 ? Date(timeIntervalSince1970: startSec) : nil
        return ProcessLineage(
            ppid: Int32(bsd.pbi_ppid),
            pgid: Int32(bsd.pbi_pgid),
            uid: bsd.pbi_uid,
            startedAt: startedAt,
            isStopped: Int32(bsd.pbi_status) == SSTOP
        )
    }
}
