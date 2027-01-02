import Foundation

public struct ProcessKey: Hashable, Codable, Sendable {
    public var pid: Int32
    public var start: UInt64          // process start time (mach absolute); survives pid reuse
    public init(pid: Int32, start: UInt64) { self.pid = pid; self.start = start }
}

/// Parent/group/ownership metadata sampled from PROC_PIDTBSDINFO. Nil when unreadable.
public struct ProcessLineage: Equatable, Sendable {
    public var ppid: Int32
    public var pgid: Int32
    public var uid: UInt32
    public var startedAt: Date?
    public var isStopped: Bool
    public init(ppid: Int32, pgid: Int32, uid: UInt32, startedAt: Date? = nil, isStopped: Bool = false) {
        self.ppid = ppid; self.pgid = pgid; self.uid = uid; self.startedAt = startedAt; self.isStopped = isStopped
    }
}

/// Sustained memory footprint growth observed over at least 60 seconds.
public struct MemoryGrowth: Equatable, Sendable {
    public var bytesPerMinute: Double
    public var observedSeconds: TimeInterval
    public init(bytesPerMinute: Double, observedSeconds: TimeInterval) {
        self.bytesPerMinute = bytesPerMinute; self.observedSeconds = observedSeconds
    }
}

public enum LeftoverConfidence: String, Codable, Equatable, Sendable {
    case confirmed   // Vital observed the parent exit and the process detached
    case likely      // Strong heuristic match (detached, dead group leader, known helper, owning app gone, >10m old)
}

public enum LeftoverReason: String, Codable, Equatable, Sendable {
    case parentExitObserved
    case groupLeaderGone
    case knownHelper
    case owningAppGone
}

/// A detached helper root plus all of its live descendants.
public struct LeftoverTree: Identifiable, Sendable {
    public var root: ProcessKey
    public var name: String
    public var members: [ProcessRow]
    public var formerOwner: String?
    public var confidence: LeftoverConfidence
    public var reasons: [LeftoverReason]
    public var footprintBytes: UInt64
    public var cpuCores: Double
    public var isProtected: Bool
    public var id: ProcessKey { root }
    public init(root: ProcessKey, name: String, members: [ProcessRow], formerOwner: String? = nil,
                confidence: LeftoverConfidence, reasons: [LeftoverReason],
                footprintBytes: UInt64, cpuCores: Double = 0, isProtected: Bool = false) {
        self.root = root; self.name = name; self.members = members; self.formerOwner = formerOwner
        self.confidence = confidence; self.reasons = reasons
        self.footprintBytes = footprintBytes; self.cpuCores = cpuCores; self.isProtected = isProtected
    }
}

public struct ProcessRow: Identifiable, Sendable {
    public var key: ProcessKey
    public var name: String
    public var path: String
    public var responsiblePid: Int32?
    public var cpuCores: Double          // 1.0 = one full core, like Activity Monitor's 100%
    public var footprintBytes: UInt64
    public var watts: Double?
    public var wakeupsPerSec: Double      // idle wake-ups: how often the process pulls the CPU out of sleep
    public var diskReadBytesPerSec: Double
    public var diskWriteBytesPerSec: Double
    public var diskWrittenTotal: UInt64   // bytes written since the process started
    public var lineage: ProcessLineage?
    public var growth: MemoryGrowth?
    /// Sanitized script/package identity for interpreter processes (`node`, `python3`, `bun`) derived once from KERN_PROCARGS2.
    /// Never stores full argument lists, environment variables, or secrets.
    public var scriptHint: String?
    public var id: ProcessKey { key }
    public var pid: Int32 { key.pid }
    public init(key: ProcessKey, name: String, path: String, responsiblePid: Int32? = nil,
                cpuCores: Double = 0, footprintBytes: UInt64 = 0, watts: Double? = nil, wakeupsPerSec: Double = 0,
                diskReadBytesPerSec: Double = 0, diskWriteBytesPerSec: Double = 0, diskWrittenTotal: UInt64 = 0,
                lineage: ProcessLineage? = nil, growth: MemoryGrowth? = nil, scriptHint: String? = nil) {
        self.diskReadBytesPerSec = diskReadBytesPerSec; self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.diskWrittenTotal = diskWrittenTotal
        self.key = key; self.name = name; self.path = path; self.responsiblePid = responsiblePid
        self.cpuCores = cpuCores; self.footprintBytes = footprintBytes; self.watts = watts; self.wakeupsPerSec = wakeupsPerSec
        self.lineage = lineage; self.growth = growth; self.scriptHint = scriptHint
    }
}

public struct AppGroup: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var bundlePath: String?
    public var processes: [ProcessRow]
    public var cpuCores: Double
    public var footprintBytes: UInt64
    public var watts: Double?
    public var wakeupsPerSec: Double
    public var diskReadBytesPerSec: Double = 0
    public var diskWriteBytesPerSec: Double = 0
    public var diskWrittenTotal: UInt64 = 0
    public var diskBytesPerSec: Double { diskReadBytesPerSec + diskWriteBytesPerSec }
    public var isProtected: Bool
    public var isSystemManaged: Bool = false  // macOS CoreServices/daemons folded into "macOS & System"
    public var isAggregate: Bool      // the "System and other users" remainder row
    public var maxGrowthBytesPerMinute: Double? {
        processes.compactMap(\.growth?.bytesPerMinute).max()
    }
    public init(id: String, name: String, bundlePath: String? = nil, processes: [ProcessRow] = [],
                cpuCores: Double = 0, footprintBytes: UInt64 = 0, watts: Double? = nil, wakeupsPerSec: Double = 0,
                isProtected: Bool = false, isSystemManaged: Bool = false, isAggregate: Bool = false) {
        self.id = id; self.name = name; self.bundlePath = bundlePath; self.processes = processes
        self.cpuCores = cpuCores; self.footprintBytes = footprintBytes; self.watts = watts; self.wakeupsPerSec = wakeupsPerSec
        self.isProtected = isProtected; self.isSystemManaged = isSystemManaged; self.isAggregate = isAggregate
    }
}

public enum RankMetric: Sendable { case cpu, memory, power, disk }

public enum Ranking {
    public static func sorted(_ groups: [AppGroup], by metric: RankMetric) -> [AppGroup] {
        func value(_ g: AppGroup) -> Double {
            switch metric {
            case .cpu: return g.cpuCores
            case .memory: return Double(g.footprintBytes)
            case .power: return g.watts ?? 0
            case .disk: return g.diskBytesPerSec
            }
        }
        return groups.sorted { value($0) > value($1) }
    }
}
