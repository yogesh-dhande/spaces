import Foundation

/// One LISTEN row of `/proc/net/tcp` or `/proc/net/tcp6`. Parsing is plain text work, so it is kept out
/// of the Linux-only enumerator and covered by tests on every platform.
struct ProcNetTCPListener: Equatable {
    let port: Int
    let address: [UInt8]
    let inode: String
}

enum ProcNetTCPTable {
    /// A process holding a socket inode through `/proc/<pid>/fd`.
    struct SocketOwner: Equatable {
        let inode: String
        let processID: Int32
        let processName: String
    }

    /// One socket per owner of a listening inode, plus an unattributed socket for every listening inode no
    /// readable `/proc/<pid>/fd` mentions (a root-owned proxy such as docker-proxy): it still accepts
    /// connections, so it counts as listening.
    static func sockets(portsByInode: [String: Int], owners: [SocketOwner]) -> [ListeningTCPSocket] {
        var sockets: [ListeningTCPSocket] = []
        var attributed: Set<String> = []
        for owner in owners {
            guard let port = portsByInode[owner.inode] else { continue }
            attributed.insert(owner.inode)
            sockets.append(ListeningTCPSocket(port: port, processID: owner.processID, processName: owner.processName))
        }
        for (inode, port) in portsByInode.sorted(by: { $0.value < $1.value }) where !attributed.contains(inode) {
            sockets.append(ListeningTCPSocket(port: port, processID: nil, processName: nil))
        }
        return sockets
    }

    /// Rows are `sl local_address rem_address st tx:rx tr:when retrnsmt uid timeout inode ...`, with
    /// `local_address` as `<hex address>:<hex port>` and state `0A` for LISTEN. The kernel prints an
    /// address as native-endian 32-bit words, so on the little-endian machines Spaces runs on each
    /// word's bytes come out reversed relative to network order; they are reversed back here.
    static func listeners(in contents: String) -> [ProcNetTCPListener] {
        contents.split(separator: "\n").dropFirst().compactMap { line in
            let columns = line.split(separator: " ", omittingEmptySubsequences: true)
            guard columns.count > 9, columns[3] == "0A" else { return nil }
            let local = columns[1].split(separator: ":")
            guard local.count == 2, let port = Int(local[1], radix: 16), let address = networkOrderAddress(hex: local[0]) else { return nil }
            return ProcNetTCPListener(port: port, address: address, inode: String(columns[9]))
        }
    }

    private static func networkOrderAddress(hex: Substring) -> [UInt8]? {
        guard hex.count == 8 || hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let wordEnd = hex.index(index, offsetBy: 8)
            var word: [UInt8] = []
            var byteStart = index
            while byteStart < wordEnd {
                let byteEnd = hex.index(byteStart, offsetBy: 2)
                guard let byte = UInt8(hex[byteStart..<byteEnd], radix: 16) else { return nil }
                word.append(byte)
                byteStart = byteEnd
            }
            bytes.append(contentsOf: word.reversed())
            index = wordEnd
        }
        return bytes
    }
}
