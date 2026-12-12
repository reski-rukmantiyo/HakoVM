import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import HakoCore
import Virtualization

// The data plane of the userspace network modes (`internal`, `egress`): a
// virtio-net NIC backed by one end of a datagram socket pair, one Ethernet
// frame per datagram. Whatever holds the other end sees every frame the guest
// sends and decides what it receives.

/// A NIC whose frames go to a socket this process owns.
struct FileHandleNIC: Interface, VZInterface {
    let fd: Int32
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address?
    let macAddress: ContainerizationExtras.MACAddress?

    init(fd: Int32, address: UInt32, prefix: Int, gateway: UInt32?, mac: MACAddress48) throws {
        self.fd = fd
        ipv4Address = try CIDRv4("\(IPv4Subnet.format(address))/\(prefix)")
        ipv4Gateway = try gateway.map { try IPv4Address(IPv4Subnet.format($0)) }
        macAddress = try ContainerizationExtras.MACAddress(mac.description)
    }

    func device() throws -> VZVirtioNetworkDeviceConfiguration {
        let config = VZVirtioNetworkDeviceConfiguration()
        if let mac = macAddress.flatMap({ VZMACAddress(string: $0.description) }) { config.macAddress = mac }
        config.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: FileHandle(fileDescriptor: fd, closeOnDealloc: false))
        return config
    }
}

enum FramePair {
    /// A connected pair of datagram sockets sized for Ethernet frames: one end for the
    /// VM, one for whatever forwards its frames.
    static func make() throws -> (vm: Int32, plane: Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else { throw HakoError("socketpair: \(String(cString: strerror(errno)))") }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            // Virtualization.framework wants the receive buffer at least twice the send buffer.
            var snd: Int32 = 256 * 1024, rcv: Int32 = 1024 * 1024
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, socklen_t(MemoryLayout<Int32>.size))
        }
        return (fds[0], fds[1])
    }
}

/// Sending a file descriptor with a JSON line over a Unix stream socket (SCM_RIGHTS).
enum FDPass {
    // Darwin: cmsghdr is 12 bytes, aligned to 4; CMSG_SPACE(sizeof(int)) is 16.
    static let headerSize = MemoryLayout<cmsghdr>.size
    static let spaceForOne = (headerSize + 3) & ~3 + 4

    /// Sends `object` as one line, with `fd` attached to its first byte.
    static func send(_ sock: Int32, _ object: [String: Any], passing fd: Int32) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return false }
        line.append(0x0A)
        var control = [UInt8](repeating: 0, count: spaceForOne)
        control.withUnsafeMutableBytes { c in
            let h = c.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
            h.pointee.cmsg_len = socklen_t(headerSize + 4)
            h.pointee.cmsg_level = SOL_SOCKET
            h.pointee.cmsg_type = SCM_RIGHTS
            c.storeBytes(of: fd, toByteOffset: (headerSize + 3) & ~3, as: Int32.self)
        }
        var sent = 0
        let ok = line.withUnsafeMutableBytes { body -> Bool in
            // The descriptor goes with the first chunk; a short write sends the rest plainly.
            var iov = iovec(iov_base: body.baseAddress, iov_len: body.count)
            let n = withUnsafeMutablePointer(to: &iov) { iovp in
                control.withUnsafeMutableBytes { c -> Int in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    return sendmsg(sock, &msg, 0)
                }
            }
            guard n > 0 else { return false }
            sent = n
            while sent < body.count {
                let m = write(sock, body.baseAddress! + sent, body.count - sent)
                if m < 0 && errno == EINTR { continue }
                guard m > 0 else { return false }
                sent += m
            }
            return true
        }
        return ok
    }

    /// Reads one line, collecting any descriptors sent with it. Times out after 10 s.
    static func receiveLine(_ sock: Int32, maxLine: Int = 1 << 16) throws -> (Data, [Int32]) {
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        defer {
            var zero = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        }
        var line = Data(), fds: [Int32] = []
        var control = [UInt8](repeating: 0, count: 64)
        while true {
            var b: UInt8 = 0
            let n = withUnsafeMutablePointer(to: &b) { bp -> Int in
                var iov = iovec(iov_base: bp, iov_len: 1)
                return withUnsafeMutablePointer(to: &iov) { iovp in
                    control.withUnsafeMutableBytes { c -> Int in
                        var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                         msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                        let n = recvmsg(sock, &msg, 0)
                        if n > 0 { fds += descriptors(msg) }
                        return n
                    }
                }
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { fds.forEach { close($0) }; throw HakoError("the peer went away before answering") }
            if b == 0x0A { return (line, fds) }
            line.append(b)
            if line.count > maxLine { fds.forEach { close($0) }; throw HakoError("oversized reply") }
        }
    }

    static func descriptors(_ msg: msghdr) -> [Int32] {
        guard let base = msg.msg_control, msg.msg_controllen >= headerSize else { return [] }
        var out: [Int32] = []
        var off = 0
        while off + headerSize <= Int(msg.msg_controllen) {
            let h = (base + off).assumingMemoryBound(to: cmsghdr.self).pointee
            let len = Int(h.cmsg_len)
            guard len >= headerSize, off + len <= Int(msg.msg_controllen) else { break }
            if h.cmsg_level == SOL_SOCKET && h.cmsg_type == SCM_RIGHTS {
                let dataOff = (headerSize + 3) & ~3
                var i = dataOff
                while i + 4 <= len {
                    let fd = (base + off + i).loadUnaligned(as: Int32.self)
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                    out.append(fd)
                    i += 4
                }
            }
            off += (len + 3) & ~3
        }
        return out
    }
}

/// The switch of an `internal` network: one reader thread per port, the
/// forwarding decision in `SwitchTable`.
final class SwitchPlane: @unchecked Sendable {
    private let lock = NSLock()
    private var table = SwitchTable()
    private var fds: [Int: Int32] = [:]

    func add(_ id: Int, _ port: SwitchTable.Port, fd: Int32) {
        lock.withLock { table.add(id, port); fds[id] = fd }
        let t = Thread { [self] in read(id, fd) }
        t.name = "switch port \(id)"
        t.start()
    }

    /// Disconnects a port; its reader thread closes the socket.
    func remove(_ id: Int) {
        lock.withLock {
            table.remove(id)
            if let fd = fds.removeValue(forKey: id) { shutdown(fd, SHUT_RDWR) }
        }
    }

    private func read(_ id: Int, _ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            let frame = Array(buf[0..<n])
            lock.withLock {
                switch table.decide(frame, from: id) {
                case .forward(let to):
                    if let out = fds[to] { _ = frame.withUnsafeBytes { send(out, $0.baseAddress, $0.count, MSG_DONTWAIT) } }
                case .reply(let bytes):
                    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
                case .drop:
                    break
                }
            }
        }
        // Under the lock, so that no forward can write to the number once it is reused.
        lock.withLock {
            if fds[id] == fd { fds[id] = nil; table.remove(id) }
            close(fd)
        }
    }
}
