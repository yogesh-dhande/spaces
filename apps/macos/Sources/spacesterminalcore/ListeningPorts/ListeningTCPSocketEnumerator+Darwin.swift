#if os(macOS)
    import Darwin
    import Foundation

    extension ListeningTCPSocketEnumerator {
        /// `insi_lport` holds the port in network byte order in its low 16 bits, and `insi_laddr` is a union
        /// of the IPv4 address (in `ina_46`) and the IPv6 address (`ina_6`), selected by `insi_vflag`.
        ///
        /// `includeBoundNotListening` also returns sockets in the CLOSED state with a local port, which is
        /// what a bound-but-not-listening socket reports.
        static func darwinListeningSockets(includeBoundNotListening: Bool) -> [ListeningTCPSocket] {
            let attributed = darwinAttributedSockets(includeBoundNotListening: includeBoundNotListening)
            // libproc only shows this user's processes. The kernel's TCP control block list shows every
            // listener on the machine, so a port it reports that no visible process owns is listed
            // without a process.
            let attributedPorts = Set(attributed.map(\.port))
            let unattributed = darwinKernelListenerPorts(includeBoundNotListening: includeBoundNotListening).subtracting(attributedPorts)
            return attributed + unattributed.sorted().map { ListeningTCPSocket(port: $0, processID: nil, processName: nil) }
        }

        /// Loopback-reachable local ports of every TCP socket in LISTEN (or CLOSED with a port, when
        /// `includeBoundNotListening`), from the `net.inet.tcp.pcblist_n` sysctl that `netstat -an` reads.
        ///
        /// The sysctl is an `xinpgen` header followed by one record per socket. A record is a run of
        /// items, each starting with `u32 length, u32 kind`; the TCP record ends with its `XSO_TCPCB`
        /// item. The kernel's structures are private (not in the SDK), so the offsets below, measured
        /// from the start of an item, are the layout of `xinpcb_n` and `xtcpcb_n`: `inp_lport` (network
        /// order) at 18, `inp_vflag` at 44, the local address slot at 64 with an IPv4 address in its last
        /// four bytes, and `t_state` at 36 in the TCP item. A record that does not have the expected
        /// shape ends the walk, so a layout change yields fewer ports rather than wrong ones.
        static func darwinKernelListenerPorts(includeBoundNotListening: Bool) -> Set<Int> {
            var size = 0
            guard sysctlbyname("net.inet.tcp.pcblist_n", nil, &size, nil, 0) == 0, size > 0 else { return [] }
            // The table can grow between the size query and the read; the slack covers that.
            var buffer = [UInt8](repeating: 0, count: size + size / 8 + 4096)
            size = buffer.count
            guard sysctlbyname("net.inet.tcp.pcblist_n", &buffer, &size, nil, 0) == 0 else { return [] }

            func u32(_ offset: Int) -> Int { Int(buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }) }
            func u16(_ offset: Int) -> UInt16 { buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) } }
            func aligned(_ length: Int) -> Int { (length + 7) & ~7 }
            let kindInpcb = 0x010
            let kindTcpcb = 0x020
            let stateListen = Int(TSI_S_LISTEN)
            let stateClosed = Int(TSI_S_CLOSED)

            var ports: Set<Int> = []
            guard size >= 24 else { return [] }
            var offset = aligned(u32(0))
            while offset + 8 <= size {
                var inpcb: Int?
                var tcpcb: Int?
                var next = offset
                while next + 8 <= size {
                    let length = u32(next)
                    guard length >= 8, next + length <= size else { return ports }
                    let kind = u32(next + 4)
                    if kind == kindInpcb { inpcb = next }
                    next += aligned(length)
                    if kind == kindTcpcb {
                        tcpcb = next - aligned(length)
                        break
                    }
                }
                // The trailing `xinpgen` (length 24, no items) ends the table.
                guard let inpcb, let tcpcb, inpcb + 84 <= size, tcpcb + 40 <= size else { break }
                offset = next
                let state = u32(tcpcb + 36)
                guard state == stateListen || (includeBoundNotListening && state == stateClosed) else { continue }
                let vflag = Int(buffer[inpcb + 44])
                let address: [UInt8]
                if vflag & Int(INI_IPV6) != 0 {
                    address = Array(buffer[(inpcb + 64)..<(inpcb + 80)])
                } else if vflag & Int(INI_IPV4) != 0 {
                    address = Array(buffer[(inpcb + 76)..<(inpcb + 80)])
                } else {
                    continue
                }
                guard ListeningTCPSocket.isLoopbackReachable(address: address) else { continue }
                let port = Int(UInt16(bigEndian: u16(inpcb + 18)))
                if port > 0 { ports.insert(port) }
            }
            return ports
        }

        private static func darwinAttributedSockets(includeBoundNotListening: Bool) -> [ListeningTCPSocket] {
            let pidCount = proc_listallpids(nil, 0)
            guard pidCount > 0 else { return [] }
            var pids = [pid_t](repeating: 0, count: Int(pidCount) + 16)
            let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            guard filled > 0 else { return [] }

            var sockets: [ListeningTCPSocket] = []
            for pid in pids.prefix(Int(filled)) where pid > 0 {
                let listSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
                guard listSize > 0 else { continue }
                var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(listSize) / MemoryLayout<proc_fdinfo>.size)
                let written = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, listSize)
                guard written > 0 else { continue }
                var name: String?
                for descriptor in descriptors.prefix(Int(written) / MemoryLayout<proc_fdinfo>.size)
                where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                    var info = socket_fdinfo()
                    let infoSize = proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
                    guard infoSize == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                    let tcp = info.psi.soi_proto.pri_tcp
                    guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) || (includeBoundNotListening && tcp.tcpsi_state == Int32(TSI_S_CLOSED)) else {
                        continue
                    }
                    let local = tcp.tcpsi_ini
                    let address: [UInt8]
                    if Int32(local.insi_vflag) & INI_IPV6 != 0 {
                        address = withUnsafeBytes(of: local.insi_laddr.ina_6) { Array($0) }
                    } else if Int32(local.insi_vflag) & INI_IPV4 != 0 {
                        address = withUnsafeBytes(of: local.insi_laddr.ina_46.i46a_addr4) { Array($0) }
                    } else {
                        continue
                    }
                    guard ListeningTCPSocket.isLoopbackReachable(address: address) else { continue }
                    let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: local.insi_lport)))
                    if name == nil {
                        var nameBuffer = [CChar](repeating: 0, count: 256)
                        name = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 ? String(cString: nameBuffer) : "pid \(pid)"
                    }
                    sockets.append(ListeningTCPSocket(port: port, processID: pid, processName: name ?? "pid \(pid)"))
                }
            }
            return sockets
        }
    }
#endif
