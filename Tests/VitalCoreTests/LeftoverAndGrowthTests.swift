import Foundation
import Testing
@testable import VitalCore

@Test func processTreeHandlesSubtreesAndCycles() {
    let r1 = ProcessRow(key: .init(pid: 10, start: 1), name: "root", path: "/bin/root", lineage: .init(ppid: 1, pgid: 10, uid: 501))
    let r2 = ProcessRow(key: .init(pid: 11, start: 2), name: "child", path: "/bin/child", lineage: .init(ppid: 10, pgid: 10, uid: 501))
    let r3 = ProcessRow(key: .init(pid: 12, start: 3), name: "grand", path: "/bin/grand", lineage: .init(ppid: 11, pgid: 10, uid: 501))
    let tree = ProcessTree([r1, r2, r3])
    #expect(tree.subtree(rootPid: 10).map(\.pid) == [10, 11, 12])

    // Cycle safety: 20 -> 21 -> 20 must terminate without hanging.
    let c1 = ProcessRow(key: .init(pid: 20, start: 1), name: "a", path: "/a", lineage: .init(ppid: 21, pgid: 20, uid: 501))
    let c2 = ProcessRow(key: .init(pid: 21, start: 2), name: "b", path: "/b", lineage: .init(ppid: 20, pgid: 20, uid: 501))
    let cyclic = ProcessTree([c1, c2])
    #expect(cyclic.subtree(rootPid: 20).map(\.pid) == [20, 21])
}

@Test func ppidOneAloneAndManagedServicesAreNeverFlagged() {
    let now = Date()
    let old = now.addingTimeInterval(-3600)
    let rows = [
        // Normal ppid=1 process leading its own group
        ProcessRow(key: .init(pid: 100, start: 1), name: "node", path: "/opt/homebrew/bin/node",
                   footprintBytes: 200_000_000, lineage: .init(ppid: 1, pgid: 100, uid: 501, startedAt: old)),
        // Managed service (ollama) even with dead pgid
        ProcessRow(key: .init(pid: 101, start: 2), name: "ollama", path: "/usr/local/bin/ollama",
                   footprintBytes: 2_000_000_000, lineage: .init(ppid: 1, pgid: 999, uid: 501, startedAt: old)),
        // Running app helper (Spotify helper while Spotify is running)
        ProcessRow(key: .init(pid: 102, start: 3), name: "Spotify", path: "/Applications/Spotify.app/Contents/MacOS/Spotify",
                   footprintBytes: 300_000_000, lineage: .init(ppid: 1, pgid: 102, uid: 501, startedAt: old)),
        ProcessRow(key: .init(pid: 103, start: 4), name: "Spotify Helper", path: "/Applications/Spotify.app/Contents/Frameworks/Spotify Helper.app/Contents/MacOS/Spotify Helper",
                   footprintBytes: 200_000_000, lineage: .init(ppid: 1, pgid: 998, uid: 501, startedAt: old)),
    ]
    let classifier = LeftoverClassifier()
    let found = classifier.classify(rows: rows, now: now, currentUID: 501, selfPid: 1)
    #expect(found.isEmpty)
}

@Test func observedParentExitProducesConfirmedLeftoverTreeWithDescendants() {
    let now = Date()
    let classifier = LeftoverClassifier()
    let parent = ProcessRow(key: .init(pid: 200, start: 10), name: "claude", path: "/usr/local/bin/claude",
                            footprintBytes: 150_000_000, lineage: .init(ppid: 1, pgid: 200, uid: 501, startedAt: now))
    let child = ProcessRow(key: .init(pid: 201, start: 11), name: "mcp-server-github", path: "/usr/local/bin/mcp-server-github",
                           footprintBytes: 120_000_000, lineage: .init(ppid: 200, pgid: 200, uid: 501, startedAt: now))
    let grand = ProcessRow(key: .init(pid: 202, start: 12), name: "node", path: "/usr/local/bin/node",
                           footprintBytes: 80_000_000, lineage: .init(ppid: 201, pgid: 200, uid: 501, startedAt: now))

    // Pass 1: parent alive -> no leftovers.
    #expect(classifier.classify(rows: [parent, child, grand], now: now, currentUID: 501, selfPid: 1).isEmpty)

    // Pass 2: parent exited, child reparented to PID 1, grandchild still under child.
    let detachedChild = ProcessRow(key: child.key, name: child.name, path: child.path,
                                   footprintBytes: child.footprintBytes,
                                   lineage: .init(ppid: 1, pgid: 200, uid: 501, startedAt: now))
    let trees = classifier.classify(rows: [detachedChild, grand], now: now.addingTimeInterval(2), currentUID: 501, selfPid: 1)
    #expect(trees.count == 1)
    #expect(trees[0].confidence == .confirmed)
    #expect(trees[0].formerOwner == "claude")
    #expect(trees[0].members.map(\.pid) == [201, 202])
    #expect(trees[0].footprintBytes == 200_000_000)
}

@Test func likelyLeftoverRequiresAllSignalsAndExcludesFromAppGrouping() {
    let now = Date()
    let old = now.addingTimeInterval(-900) // 15 min old
    let orphan = ProcessRow(key: .init(pid: 300, start: 20), name: "playwright-chromium", path: "/Users/dev/.cache/ms-playwright/chromium",
                            responsiblePid: 9999, // dead responsible app
                            footprintBytes: 500_000_000,
                            lineage: .init(ppid: 1, pgid: 9999, uid: 501, startedAt: old))
    let liveApp = ProcessRow(key: .init(pid: 400, start: 21), name: "Dia", path: "/Applications/Dia.app/Contents/MacOS/Dia",
                             footprintBytes: 1_000_000_000,
                             lineage: .init(ppid: 1, pgid: 400, uid: 501, startedAt: old))

    let classifier = LeftoverClassifier()
    let trees = classifier.classify(rows: [orphan, liveApp], now: now, currentUID: 501, selfPid: 1)
    #expect(trees.count == 1)
    #expect(trees[0].confidence == .likely)

    // Grouping excludes leftover keys without inflating "System and other users".
    let excluded = Set(trees.flatMap { $0.members.map(\.key) })
    let groups = Grouping.group([orphan, liveApp], systemCPUCores: 0, memoryUsedBytes: 1_500_000_000, excluding: excluded, selfPid: 1)
    #expect(groups.filter { !$0.isAggregate }.map(\.name) == ["Dia"])
    let sys = groups.first { $0.isAggregate }
    #expect(sys?.footprintBytes == 0)
}

@Test func growthTrackerRequiresSustainedRiseAndIgnoresSpikes() {
    let tracker = GrowthTracker()
    let key = ProcessKey(pid: 500, start: 1)
    let spikeKey = ProcessKey(pid: 501, start: 2)
    let t0 = Date()

    var lastMap: [ProcessKey: MemoryGrowth] = [:]
    for step in 0...7 {
        let t = t0.addingTimeInterval(Double(step) * 10)
        // Steady +40 MB every 10s = +240 MB/min
        let steadyBytes = UInt64(100_000_000 + step * 40_000_000)
        // One-shot jump then flat (only 1 of 7 intervals rose -> should NOT trigger)
        let spikeBytes: UInt64 = step == 0 ? 100_000_000 : 400_000_000
        let rows = [
            ProcessRow(key: key, name: "leaker", path: "/bin/leaker", footprintBytes: steadyBytes),
            ProcessRow(key: spikeKey, name: "loader", path: "/bin/loader", footprintBytes: spikeBytes),
        ]
        lastMap = tracker.update(rows: rows, at: t)
    }

    #expect(lastMap[key] != nil)
    #expect((lastMap[key]?.bytesPerMinute ?? 0) > 200_000_000)
    #expect(lastMap[spikeKey] == nil)
}

private final class StubControl: ProcessControl, @unchecked Sendable {
    var signals: [(Int32, Int32)] = []
    var alive: Set<ProcessKey> = []
    func signal(_ pid: Int32, _ sig: Int32) -> Int32 {
        signals.append((pid, sig))
        if sig == SIGCONT || sig == SIGKILL { alive = alive.filter { $0.pid != pid } }
        return 0
    }
    func isAlive(_ key: ProcessKey) -> Bool { alive.contains(key) }
    func gracefulQuit(_ pid: Int32) -> Bool { false }
}

@Test func quitTreeSendsSIGCONTAfterSIGTERMForStoppedProcess() async {
    let stub = StubControl()
    let key = ProcessKey(pid: 600, start: 99)
    stub.alive = [key]
    let row = ProcessRow(key: key, name: "worker", path: "/bin/worker",
                         lineage: .init(ppid: 1, pgid: 600, uid: 501, isStopped: true))
    let actions = ProcessActions(control: stub, selfPid: 1)
    let outcome = await actions.quitTree([row], force: false, timeout: 0.5)
    #expect(outcome == .gone)
    #expect(stub.signals.map(\.1) == [SIGTERM, SIGCONT])
}

@Test func opusReviewRegressionsNohupSubstringAndManagedDescendants() {
    let now = Date()
    let classifier = LeftoverClassifier()

    // 1. Substring collision: "invite-service" must NOT match "vite".
    let invite = ProcessRow(key: .init(pid: 800, start: 1), name: "api", path: "/Users/a/dev/invite-service/api",
                            footprintBytes: 100_000_000, lineage: .init(ppid: 1, pgid: 999, uid: 501, startedAt: now.addingTimeInterval(-900)))
    #expect(!LeftoverClassifier.isKnownHelper(invite))

    // 2. nohup-style server in its own process group with a live Terminal responsible app must NOT be confirmed.
    let term = ProcessRow(key: .init(pid: 810, start: 1), name: "Terminal", path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
                          footprintBytes: 100_000_000, lineage: .init(ppid: 1, pgid: 810, uid: 501))
    let shell = ProcessRow(key: .init(pid: 811, start: 2), name: "zsh", path: "/bin/zsh",
                           footprintBytes: 10_000_000, lineage: .init(ppid: 810, pgid: 811, uid: 501))
    let bgServer = ProcessRow(key: .init(pid: 812, start: 3), name: "myserver", path: "/usr/local/bin/myserver",
                              responsiblePid: 810, footprintBytes: 200_000_000,
                              lineage: .init(ppid: 811, pgid: 812, uid: 501))
    _ = classifier.classify(rows: [term, shell, bgServer], now: now, currentUID: 501, selfPid: 1)
    let bgDetached = ProcessRow(key: bgServer.key, name: bgServer.name, path: bgServer.path,
                                responsiblePid: 810, footprintBytes: bgServer.footprintBytes,
                                lineage: .init(ppid: 1, pgid: 812, uid: 501))
    #expect(classifier.classify(rows: [term, bgDetached], now: now.addingTimeInterval(2), currentUID: 501, selfPid: 1).isEmpty)

    // 3. Managed service (postgres) and GUI .app below an orphaned helper are pruned from members.
    let parent = ProcessRow(key: .init(pid: 820, start: 1), name: "claude", path: "/usr/local/bin/claude",
                            lineage: .init(ppid: 1, pgid: 820, uid: 501))
    let orphan = ProcessRow(key: .init(pid: 821, start: 2), name: "mcp-server-db", path: "/usr/local/bin/mcp-server-db",
                            footprintBytes: 100_000_000, lineage: .init(ppid: 820, pgid: 820, uid: 501))
    let pg = ProcessRow(key: .init(pid: 822, start: 3), name: "postgres", path: "/opt/homebrew/bin/postgres",
                        footprintBytes: 200_000_000, lineage: .init(ppid: 821, pgid: 820, uid: 501))
    let gui = ProcessRow(key: .init(pid: 823, start: 4), name: "Electron", path: "/Applications/Electron.app/Contents/MacOS/Electron",
                         footprintBytes: 300_000_000, lineage: .init(ppid: 821, pgid: 820, uid: 501))
    _ = classifier.classify(rows: [parent, orphan, pg, gui], now: now, currentUID: 501, selfPid: 1)
    let orphanDetached = ProcessRow(key: orphan.key, name: orphan.name, path: orphan.path,
                                    footprintBytes: orphan.footprintBytes,
                                    lineage: .init(ppid: 1, pgid: 820, uid: 501))
    let found = classifier.classify(rows: [orphanDetached, pg, gui], now: now.addingTimeInterval(2), currentUID: 501, selfPid: 1)
    #expect(found.count == 1)
    #expect(found[0].members.map(\.pid) == [821])
}
