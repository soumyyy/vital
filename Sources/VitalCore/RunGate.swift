import Foundation
import Darwin

/// Zero-daemon concurrency gate for `vital run -- <cmd>` using kernel `flock` lock files
/// in `~/Library/Application Support/Vital/run-slots/`. Because locks are held on open file
/// descriptors inherited across `execvp`, the kernel releases the slot automatically the moment
/// the child process exits or crashes.
public enum RunGate {
    public static var defaultSlotsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Vital/run-slots")
    }

    /// Computes live recommended parallelism directly from macOS memory pressure and thermal state.
    public static func liveRecommendedSlots() -> (slots: Int, critical: Bool) {
        let mem = MemorySampler.sample()
        let thermal = ThermalSampler.read(includeSensors: false)
        let cores = max(1, ProcessInfo.processInfo.processorCount)
        let pressure = mem?.pressure ?? .normal
        let critical = pressure == .critical || thermal.state == .critical
        var rec = max(1, min(4, cores / 4))
        if pressure == .critical || thermal.state == .critical || thermal.state == .serious {
            rec = 1
        } else if pressure == .elevated || thermal.state == .fair {
            rec = min(rec, 2)
        }
        return (max(1, rec), critical)
    }

    /// Non-blocking attempt to acquire one of `0..<maxSlots` exclusive `flock` files.
    /// Returns the open file descriptor (WITHOUT `FD_CLOEXEC`, so it survives `execvp`) or `nil` if all slots are busy.
    public static func tryAcquireSlot(slotsDir: URL = defaultSlotsDirectory, maxSlots: Int) -> Int32? {
        guard maxSlots >= 1 else { return nil }
        do {
            try FileManager.default.createDirectory(at: slotsDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        for i in 0..<maxSlots {
            let path = slotsDir.appendingPathComponent("slot-\(i).lock").path
            let fd = open(path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                // Ensure FD_CLOEXEC is clear so the lock stays held across execvp().
                let flags = fcntl(fd, F_GETFD)
                if flags >= 0 { _ = fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC) }
                // Stamp PID for diagnostics.
                ftruncate(fd, 0)
                let pidStr = "\(getpid())\n"
                pidStr.withCString { ptr in _ = write(fd, ptr, strlen(ptr)) }
                return fd
            }
            close(fd)
        }
        return nil
    }

    public static func release(fd: Int32) {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// Waits for a slot (respecting live memory/thermal budget unless overridden) up to `timeoutSeconds`,
    /// then replaces this process with `command` via `execvp`. Returns only if waiting times out or exec fails.
    public static func acquireAndExec(
        command: [String],
        requestedSlots: Int? = nil,
        timeoutSeconds: TimeInterval = 600,
        slotsDir: URL = defaultSlotsDirectory,
        quiet: Bool = false
    ) -> Int32 {
        guard let exe = command.first, !exe.isEmpty else { return 2 }
        let deadline = Date().addingTimeInterval(max(1, timeoutSeconds))
        var announcedWait = false
        var lockFD: Int32 = -1

        while true {
            let live = liveRecommendedSlots()
            let maxSlots = max(1, min(requestedSlots ?? live.slots, live.slots))
            if !live.critical, let fd = tryAcquireSlot(slotsDir: slotsDir, maxSlots: maxSlots) {
                lockFD = fd
                break
            }
            if Date() >= deadline {
                // Timed out waiting; if pressure is not critical, fail cleanly with exit 124 (timeout).
                if !quiet {
                    FileHandle.standardError.write(Data("vital run: timed out waiting for a resource slot.\n".utf8))
                }
                return 124
            }
            if !announcedWait && !quiet {
                let reason = live.critical ? "critical memory/thermal pressure" : "all \(maxSlots) slot\(maxSlots == 1 ? "" : "s") busy"
                FileHandle.standardError.write(Data("vital run: waiting (\(reason))…\n".utf8))
                announcedWait = true
            }
            usleep(500_000)
        }

        // Replace process with target command; kernel holds lockFD until the command exits.
        var cArgs: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) }
        cArgs.append(nil)
        execvp(exe, &cArgs)

        // execvp only returns on error.
        let err = String(cString: strerror(errno))
        for p in cArgs { free(p) }
        release(fd: lockFD)
        FileHandle.standardError.write(Data("vital run: failed to execute '\(exe)': \(err)\n".utf8))
        return 127
    }
}
