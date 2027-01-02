import Foundation

public enum Protection {
    static let protectedNames: Set<String> = ["kernel_task", "launchd", "WindowServer", "loginwindow"]

    /// Processes Vital must never offer to kill.
    public static func isProtected(pid: Int32, name: String, selfPid: Int32 = getpid()) -> Bool {
        pid <= 1 || pid == selfPid || protectedNames.contains(name)
    }

    /// macOS-managed background daemons and CoreServices UI (loginwindow, ControlCenter, Dock,
    /// Spotlight, mediaanalysisd, cloudd, etc.) that users cannot meaningfully quit.
    /// Excludes Finder and user-facing `/System/Applications/` apps (Safari, Preview, Terminal, ...).
    public static func isSystemManaged(name: String, path: String, bundlePath: String?) -> Bool {
        if protectedNames.contains(name) { return true }
        if let b = bundlePath {
            if b == "/System/Library/CoreServices/Finder.app" { return false }
            if b.hasPrefix("/System/Applications/") { return false }
            return b.hasPrefix("/System/Library/")
        }
        return path.hasPrefix("/System/Library/CoreServices/")
            || path.hasPrefix("/System/Library/PrivateFrameworks/")
            || path.hasPrefix("/System/Library/Frameworks/")
            || path.hasPrefix("/usr/libexec/")
            || path.hasPrefix("/usr/sbin/")
    }
}
