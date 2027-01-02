import Foundation
import Darwin

public struct ListeningPort: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var port: UInt16
    public var address: String
    public var pid: Int32
    public var processName: String
    public var cwd: String?
    public var id: String { "\(pid):\(port):\(address)" }
    public init(port: UInt16, address: String, pid: Int32, processName: String, cwd: String? = nil) {
        self.port = port; self.address = address; self.pid = pid; self.processName = processName; self.cwd = cwd
    }
}

/// Enumerates listening TCP sockets for current-user processes using unprivileged `libproc`
/// (`PROC_PIDLISTFDS` + `PROC_PIDFDSOCKETINFO`). Never shells out to `lsof`.
public enum PortsSampler {
    public static func sample(pids: [Int32]? = nil, includeCWD: Bool = true) -> [ListeningPort] {
        let targetPIDs: [Int32]
        if let pids {
            targetPIDs = pids
        } else {
            var buf = [pid_t](repeating: 0, count: 4096)
            let count = max(0, min(buf.count, Int(proc_listallpids(&buf, Int32(buf.count * MemoryLayout<pid_t>.size)))))
            targetPIDs = Array(buf.prefix(count)).filter { $0 > 0 }
        }

        var results: [ListeningPort] = []
        var seen = Set<String>()

        for pid in targetPIDs {
            let ports = listeningSockets(for: pid)
            guard !ports.isEmpty else { continue }
            let name = processName(pid)
            let cwd = includeCWD ? ProcessCWD.cwd(of: pid) : nil
            for (port, addr) in ports {
                let key = "\(pid):\(port):\(addr)"
                if seen.insert(key).inserted {
                    results.append(ListeningPort(port: port, address: addr, pid: pid, processName: name, cwd: cwd))
                }
            }
        }
        return results.sorted { a, b in a.port != b.port ? a.port < b.port : a.pid < b.pid }
    }

    private static func listeningSockets(for pid: pid_t) -> [(UInt16, String)] {
        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufSize > 0 else { return [] }
        let count = Int(bufSize) / MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufSize)
        guard actual > 0 else { return [] }
        let n = Int(actual) / MemoryLayout<proc_fdinfo>.size

        var out: [(UInt16, String)] = []
        for i in 0..<n {
            let fd = fds[i]
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }
            var si = socket_fdinfo()
            let siSize = Int32(MemoryLayout<socket_fdinfo>.size)
            let rc = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &si, siSize)
            guard rc == siSize else { continue }
            let family = si.psi.soi_family
            guard family == AF_INET || family == AF_INET6 else { continue }
            guard si.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = si.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }

            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            guard port > 0 else { continue }
            let addr = formatAddress(family: family, ini: tcp.tcpsi_ini)
            out.append((port, addr))
        }
        return out
    }

    private static func formatAddress(family: Int32, ini: in_sockinfo) -> String {
        if family == AF_INET {
            var a = ini.insi_laddr.ina_46.i46a_addr4
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let s = String(cString: buf)
                return s == "0.0.0.0" ? "*" : s
            }
            return "*"
        } else {
            var a = ini.insi_laddr.ina_6
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &a, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                let s = String(cString: buf)
                return s == "::" ? "*" : s
            }
            return "*"
        }
    }

    private static func processName(_ pid: pid_t) -> String {
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            let p = String(cString: pathBuf)
            if !p.isEmpty { return (p as NSString).lastPathComponent }
        }
        var nameBuf = [CChar](repeating: 0, count: 64)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        return String(cString: nameBuf)
    }
}
