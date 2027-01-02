import Foundation
import VitalCore

/// Owns the storage breakdown for the whole app run, so results survive closing and reopening the panel.
/// Scans run only while the panel is open (started from the Storage tab, cancelled when the panel closes,
/// not when the tab changes). Finished categories are cached for `StorageCache.freshFor`; a scan that was
/// cancelled resumes with only the unfinished categories. The cached result is a few kilobytes.
@MainActor
final class StorageStore: ObservableObject {
    @Published private(set) var breakdown: StorageBreakdown?
    @Published private(set) var scanning = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var capacity: StorageReading?
    @Published private(set) var fullDiskAccess: Bool?
    @Published private(set) var clutter: ClutterReport?
    @Published private(set) var scanningClutter = false

    private var generation = 0
    private var clutterGeneration = 0
    private var cancelFlag: AtomicFlag?
    private var clutterCancelFlag: AtomicFlag?
    private let names = StorageSampler.defaultDefinitions().map(\.name)
    private static let consentKey = "vital.storage.consented"
    private static var clutterCacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Vital/clutter-cache.json")
    }

    init() {
        // Load last clutter audit immediately so Storage shows Reclaimable GB in 0ms on launch.
        if let data = try? Data(contentsOf: Self.clutterCacheURL),
           let cached = try? JSONDecoder().decode(ClutterReport.self, from: data) {
            self.clutter = cached
        }
    }
    /// Personal folders the user chose to scan. macOS asks for permission only when one of these is scanned.
    @Published private(set) var consented: Set<String> = Set(UserDefaults.standard.stringArray(forKey: StorageStore.consentKey) ?? [])

    private var split: (scan: [CategoryDefinition], skipped: [String]) {
        StorageSampler.partition(StorageSampler.defaultDefinitions(), consented: consented)
    }
    private var eligibleNames: [String] { split.scan.map(\.name) }

    /// Called when the Storage tab is shown. Starts or resumes a scan unless the cache is fresh.
    func ensureFresh(busy: Bool) {
        capacity = StorageSampler.capacity() ?? capacity
        ensureClutterFresh(busy: busy)
        guard !scanning else { return }
        breakdown = (breakdown ?? .waiting(names: names)).marking(skipped: Set(split.skipped))
        let toScan = StorageCache.namesToScan(cached: breakdown, allNames: eligibleNames, now: Date())
        if !toScan.isEmpty { start(toScan, busy: busy) }
    }

    /// Throws away the cache and scans everything again.
    func rescan(busy: Bool) {
        capacity = StorageSampler.capacity() ?? capacity
        rescanClutter(busy: busy)
        stop()
        breakdown = (breakdown ?? .waiting(names: names)).marking(skipped: Set(split.skipped))
        start(eligibleNames, busy: busy)
    }

    func ensureClutterFresh(busy: Bool) {
        if scanningClutter { return }
        if let c = clutter, Date().timeIntervalSince(c.generatedAt) < StorageCache.freshFor { return }
        rescanClutter(busy: busy)
    }

    @discardableResult
    func refreshCapacity() -> UInt64? {
        if let latest = StorageSampler.capacity() {
            capacity = latest
        }
        return capacity?.availableBytes
    }

    /// Optimistically drops deleted/removed items from the current clutter report so the UI updates immediately.
    func removeClutterItems(ids: Set<String>) {
        guard !ids.isEmpty, let current = clutter else { return }
        let updated = ClutterReport(
            generatedAt: current.generatedAt,
            staleDays: current.staleDays,
            scannedRoots: current.scannedRoots,
            items: current.items.filter { !ids.contains($0.id) }
        )
        clutter = updated
        let cacheURL = Self.clutterCacheURL
        if let data = try? JSONEncoder().encode(updated) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    func rescanClutter(busy: Bool) {
        clutterCancelFlag?.set()
        let flag = AtomicFlag()
        clutterCancelFlag = flag
        clutterGeneration += 1
        let gen = clutterGeneration
        let cacheURL = Self.clutterCacheURL
        scanningClutter = true
        let qos: QualityOfService = busy ? .background : .userInitiated
        let thread = Thread { [weak self] in
            let report = ClutterAudit.scan(isCancelled: { flag.isSet }, progress: { partial, replaced in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.clutterGeneration == gen, !flag.isSet else { return }
                        if let existing = self.clutter, replaced.count < ClutterCategory.allCases.count {
                            self.clutter = existing.merging(partial: partial, replacingCategories: replaced)
                        } else {
                            self.clutter = partial
                        }
                    }
                }
            })
            guard !flag.isSet else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.clutterGeneration == gen, !flag.isSet else { return }
                    self.clutter = report
                    self.scanningClutter = false
                    if let data = try? JSONEncoder().encode(report) {
                        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: cacheURL, options: .atomic)
                    }
                }
            }
        }
        thread.qualityOfService = qos
        thread.name = "Vital clutter audit"
        thread.start()
    }

    /// The user chose to include a personal folder (Documents, Downloads, Photos...). macOS may now ask once.
    func allow(_ name: String, busy: Bool) {
        consented.insert(name)
        UserDefaults.standard.set(Array(consented), forKey: Self.consentKey)
        breakdown = (breakdown ?? .waiting(names: names)).marking(skipped: Set(split.skipped))
        if scanning { return }          // picked up by the next scan
        start([name], busy: busy)
    }

    /// Called when the panel closes. Keeps finished categories; unfinished ones go back to waiting.
    func cancel() {
        if scanningClutter {
            clutterCancelFlag?.set()
            clutterCancelFlag = nil
            clutterGeneration += 1
            scanningClutter = false
        }
        guard scanning else { return }
        stop()
        if let b = breakdown {
            breakdown = b.resetting(Set(b.categories.filter { $0.status != .done }.map(\.name)))
        }
    }

    private func stop() {
        cancelFlag?.set()
        cancelFlag = nil
        generation += 1
        scanning = false
    }

    private func start(_ scanNames: [String], busy: Bool) {
        generation += 1
        let gen = generation
        let flag = AtomicFlag()
        cancelFlag = flag
        breakdown = (breakdown ?? .waiting(names: names)).resetting(Set(scanNames))
        scanning = true
        startedAt = Date()
        fullDiskAccess = StorageSampler.hasFullDiskAccess()
        let defs = StorageSampler.defaultDefinitions().filter { scanNames.contains($0.name) }
        let qos: QualityOfService = busy ? .background : .utility     // never compete with a Mac that is already busy
        let thread = Thread { [weak self] in
            let result = StorageScanner(definitions: defs, qos: qos).scan(progress: { update in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(update, generation: gen) } }
            }, isCancelled: { flag.isSet })
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish(result, generation: gen) } }
        }
        thread.qualityOfService = qos
        thread.name = "Vital storage scan"
        thread.start()
    }

    private func apply(_ update: StorageBreakdown, generation gen: Int) {
        guard gen == generation, let b = breakdown else { return }
        breakdown = b.merging(update)
    }

    private func finish(_ result: StorageBreakdown?, generation gen: Int) {
        guard gen == generation else { return }      // a newer scan, or a cancel, owns the state now
        if let result, let b = breakdown { breakdown = b.merging(result) }
        scanning = false
    }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
