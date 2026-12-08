#if os(Linux)
    import Foundation

    extension ListeningTCPSocketEnumerator {
        /// Not compiled on macOS; the table parsing and attribution it relies on are shared with the tests
        /// (`ProcNetTCPTable`).
        static func linuxListeningSockets() -> [ListeningTCPSocket] {
            var portsByInode: [String: Int] = [:]
            for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
                guard let contents = try? String(contentsOfFile: table, encoding: .utf8) else { continue }
                for listener in ProcNetTCPTable.listeners(in: contents) where ListeningTCPSocket.isLoopbackReachable(address: listener.address) {
                    portsByInode[listener.inode] = listener.port
                }
            }
            guard !portsByInode.isEmpty else { return [] }

            var owners: [ProcNetTCPTable.SocketOwner] = []
            for entry in (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? [] {
                guard let pid = Int32(entry), let descriptors = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(entry)/fd") else {
                    continue
                }
                var name: String?
                for descriptor in descriptors {
                    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(entry)/fd/\(descriptor)"),
                        target.hasPrefix("socket:["), target.hasSuffix("]")
                    else { continue }
                    let inode = String(target.dropFirst(8).dropLast())
                    guard portsByInode[inode] != nil else { continue }
                    if name == nil {
                        let comm = (try? String(contentsOfFile: "/proc/\(entry)/comm", encoding: .utf8))?.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        name = comm.flatMap { $0.isEmpty ? nil : $0 } ?? "pid \(pid)"
                    }
                    owners.append(ProcNetTCPTable.SocketOwner(inode: inode, processID: pid, processName: name ?? "pid \(pid)"))
                }
            }
            return ProcNetTCPTable.sockets(portsByInode: portsByInode, owners: owners)
        }
    }
#endif
