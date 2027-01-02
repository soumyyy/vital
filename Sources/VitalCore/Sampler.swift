import Foundation
import AppKit
import CVitalSensors

/// Owns all sampling. Runs on a utility-QoS queue, never the main thread. Publishes immutable snapshots.
public final class Sampler {
    private let queue = DispatchQueue(label: "dev.soumya.vital.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var gate = TickGate()
    private var mode: SamplerMode = .closed
    private var multiplier = 1.0
    private var scheduledInterval: TimeInterval = 0
    private var lastUnresponsive: (pids: Set<Int32>, time: Date)?
    private var running = false

    private let cpu = CPUSampler()
    private let processes = ProcessSampler()
    private var smoother = CPUSmoother()
    private let growthTracker = GrowthTracker()
    private let leftoverClassifier = LeftoverClassifier()
    private let networkSampler = NetworkSampler()
    private var lastBattery: (reading: BatteryReading?, time: Date)?
    private var lastBlockers: (blocks: [Int32: SleepBlock], time: Date)?
    private var load = LoadEvaluator()
    private var lastSwap: (bytes: UInt64, time: Date)?
    private var lastPageIns: (count: UInt64, time: Date)?
    private var lastStorage: (reading: StorageReading, time: Date)?
    private var lastClosedParentScan: Date = .distantPast
    private var primedProcesses = false
    private var primedAt: Date?
    private var observers: [NSObjectProtocol] = []

    private let lock = NSLock()
    private var _latest = Snapshot.empty
    public var latest: Snapshot { lock.lock(); defer { lock.unlock() }; return _latest }
    private let onSnapshot: @Sendable (Snapshot) -> Void

    public init(onSnapshot: @escaping @Sendable (Snapshot) -> Void) { self.onSnapshot = onSnapshot }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            observeSleepWake()
            scheduleTimer()
            tick()
        }
    }

    public func stop() {
        queue.async { [self] in
            running = false
            timer?.cancel(); timer = nil
            observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
            observers = []
        }
    }

    /// Takes a fresh sample right now (the panel's refresh button). Skipped if a tick is already running.
    public func refreshNow() { queue.async { [self] in if running { tick() } } }

    /// Takes the first process reading before the panel opens (the pointer is over the menu bar icon), so the
    /// app list has the deltas it needs the moment the panel appears. No snapshot is published.
    public func prime() {
        queue.async { [self] in
            guard running, mode == .closed, !gate.isRunning else { return }
            let now = Date()
            if let at = primedAt, now.timeIntervalSince(at) < SamplerPolicy.primeFreshFor { return }
            primeProcesses(at: now)
        }
    }

    private func primeProcesses(at date: Date) {
        processes.reset(); smoother.resetProcesses()
        var sample = processes.sample()
        sample.rows = smoother.smooth(rows: sample.rows, at: date)
        primedProcesses = true
        primedAt = date
    }

    public func setMode(_ newMode: SamplerMode) {
        queue.async { [self] in
            guard newMode != mode else { return }
            mode = newMode
            multiplier = 1
            if newMode == .closed {
                // Keep leftoverClassifier across panel closes so observed parent exits survive!
                processes.reset(); smoother.resetProcesses(); growthTracker.reset(); networkSampler.reset(); primedProcesses = false; primedAt = nil
                lastBattery = nil; lastBlockers = nil; lastUnresponsive = nil
            } else if let at = primedAt, Date().timeIntervalSince(at) > SamplerPolicy.primeFreshFor {
                processes.reset(); smoother.resetProcesses(); growthTracker.reset(); primedProcesses = false; primedAt = nil   // too old to give a fair rate
            }
            if running {
                scheduleTimer(); tick()
                // Nothing to diff against yet: take the second reading half a second later instead of after a full interval.
                if newMode == .open, !latest.hasProcessData {
                    queue.asyncAfter(deadline: .now() + SamplerPolicy.firstDeltaDelay) { [self] in if running, mode == .open { tick() } }
                }
            }
        }
    }

    private func scheduleTimer() {
        timer?.cancel()
        let interval = SamplerPolicy.baseInterval(mode, band: load.band) * multiplier
        scheduledInterval = interval
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 200)))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        let pause: (Notification) -> Void = { [weak self] _ in
            self?.queue.async { self?.timer?.cancel(); self?.timer = nil }
        }
        let resume: (Notification) -> Void = { [weak self] _ in
            self?.queue.async {
                guard let self, self.running else { return }
                // Counters are meaningless across sleep: drop all deltas and start clean.
                self.cpu.reset(); self.processes.reset(); self.smoother.reset(); self.growthTracker.reset(); self.leftoverClassifier.reset(); self.networkSampler.reset(); self.primedProcesses = false; self.lastSwap = nil; self.lastPageIns = nil
                self.scheduleTimer(); self.tick()
            }
        }
        observers = [
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil, using: pause),
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: nil, using: pause),
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil, using: resume),
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil, using: resume),
        ]
    }

    private func tick() {
        guard gate.begin() else { return }
        let started = Date()
        defer { gate.end() }

        let rawCPU = cpu.sample()
        let cpuReading = rawCPU.map { smoother.smooth($0, at: started) }
        let memory = MemorySampler.sample()
        let open = mode == .open

        var swapGrowth = 0.0
        if let memory {
            if let last = lastSwap {
                let dt = started.timeIntervalSince(last.time)
                if dt > 0 { swapGrowth = max(0, (Double(memory.swapUsedBytes) - Double(last.bytes)) / dt) }
            }
            lastSwap = (memory.swapUsedBytes, started)
        }

        var pageIn = 0.0
        if let memory {
            if let last = lastPageIns {
                pageIn = MemoryMath.pageInBytesPerSec(prev: last.count, cur: memory.pageIns, pageSize: memory.pageSize,
                                                      seconds: started.timeIntervalSince(last.time))
            }
            lastPageIns = (memory.pageIns, started)
        }

        let thermal = ThermalSampler.read(includeSensors: open)

        var storage = lastStorage?.reading
        if storage == nil || open && started.timeIntervalSince(lastStorage!.time) > 30 || started.timeIntervalSince(lastStorage?.time ?? .distantPast) > 120 {
            if let r = StorageSampler.capacity() { storage = r; lastStorage = (r, started) }
        }

        var groups: [AppGroup] = []
        var leftovers: [LeftoverTree] = []
        var agents: [AgentTree] = []
        var unresponsive = Set<Int32>()
        var hasProcessData = false
        if open {
            var sample = processes.sample()
            let me = getpid()
            sample.rows.removeAll { $0.pid == me }       // Vital never lists itself
            sample.rows = smoother.smooth(rows: sample.rows, at: started)
            let growthMap = growthTracker.update(rows: sample.rows, at: started)
            if !growthMap.isEmpty {
                for i in sample.rows.indices {
                    if let g = growthMap[sample.rows[i].key] { sample.rows[i].growth = g }
                }
            }
            hasProcessData = primedProcesses
            primedProcesses = true
            primedAt = nil
            if hasProcessData {
                leftovers = leftoverClassifier.classify(rows: sample.rows, now: started)
                let leftoverKeys = Set(leftovers.flatMap { $0.members.map(\.key) })
                agents = AgentDetector.detect(rows: sample.rows, excluding: leftoverKeys, sleepBlockers: lastBlockers?.blocks ?? [:])
                let sysCores = cpuReading.map { $0.total * Double($0.perCore.count) }
                // Keep all processes in `groups` so CPU and Heat tabs never lose visibility of leftover hogs.
                groups = Grouping.group(sample.rows, systemCPUCores: sysCores, memoryUsedBytes: memory?.usedBytes)
                if lastUnresponsive == nil || started.timeIntervalSince(lastUnresponsive!.time) >= SamplerPolicy.unresponsiveCheckInterval {
                    var found = Set<Int32>()
                    for g in groups where g.bundlePath != nil {
                        for p in g.processes where NSRunningApplication(processIdentifier: p.pid)?.activationPolicy == .regular {
                            if vs_app_unresponsive(p.pid) == 1 { found.insert(p.pid) }
                        }
                    }
                    lastUnresponsive = (found, started)
                }
                unresponsive = lastUnresponsive?.pids ?? []
            }
        } else if started.timeIntervalSince(lastClosedParentScan) >= 60 {
            lastClosedParentScan = started
            leftoverClassifier.observeParents(entries: ProcessSampler.sampleParentEntries())
        }

        let network = networkSampler.sample(at: started)          // a few counter reads: kept while closed for the 24 hour history
        var battery: BatteryReading?
        var blockers: [Int32: SleepBlock] = [:]
        if open {
            if lastBattery == nil || started.timeIntervalSince(lastBattery!.time) >= 5 {
                lastBattery = (BatterySampler.read(), started)
            }
            battery = lastBattery?.reading
            if lastBlockers == nil || started.timeIntervalSince(lastBlockers!.time) >= 3 {
                lastBlockers = (SleepBlockers.read(), started)
            }
            blockers = lastBlockers?.blocks ?? [:]
        }

        let band = load.update(LoadInput(cpu: rawCPU?.total ?? 0,
                                         pressure: memory?.pressure ?? .normal,
                                         swapGrowthBytesPerSec: swapGrowth,
                                         thermal: thermal.state), at: started)

        let snap = Snapshot(date: started, cpu: cpuReading, memory: memory, storage: storage, thermal: thermal,
                            groups: groups, unresponsivePIDs: unresponsive, swapGrowthBytesPerSec: swapGrowth,
                            band: band, hasProcessData: hasProcessData,
                            network: network, battery: battery, sleepBlockers: blockers,
                            pageInBytesPerSec: pageIn, leftovers: leftovers, agents: agents)
        lock.lock(); _latest = snap; lock.unlock()
        onSnapshot(snap)

        let base = SamplerPolicy.baseInterval(mode, band: band)
        let newMultiplier = SamplerPolicy.adapt(multiplier: multiplier, tickDuration: Date().timeIntervalSince(started), base: base)
        multiplier = newMultiplier
        // Reschedule when backing off, or when the calm/busy band changes the closed-panel interval.
        if running, abs(base * multiplier - scheduledInterval) > 0.01 { scheduleTimer() }
    }
}
