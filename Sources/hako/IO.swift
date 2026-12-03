import Containerization
import Foundation
import HakoCore

/// Collects process output in memory, up to a limit.
final class BufferWriter: Writer, @unchecked Sendable {
    let buffer: CappedBuffer
    init(limit: Int) { buffer = CappedBuffer(limit: limit) }
    func write(_ data: Data) throws { buffer.append(data) }
    func close() throws {}
}

final class DiscardWriter: Writer, @unchecked Sendable {
    func write(_ data: Data) throws {}
    func close() throws {}
}

/// Streams process output to a host file handle. When the handle is a terminal
/// the bytes pass through `TerminalFilter` first, unless `raw` is set.
final class HandleWriter: Writer, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var filter: TerminalFilter?

    init(_ handle: FileHandle, raw: Bool = false) {
        self.handle = handle
        self.filter = (!raw && isatty(handle.fileDescriptor) == 1) ? TerminalFilter() : nil
    }

    func write(_ data: Data) throws {
        let out: Data = lock.withLock { filter?.filter(data) ?? data }
        if !out.isEmpty { try handle.write(contentsOf: out) }
    }
    func close() throws {}
}

/// Feeds a fixed buffer to a guest process as its standard input.
struct DataStream: ReaderStream {
    let data: Data
    func stream() -> AsyncStream<Data> {
        AsyncStream { c in
            if !data.isEmpty { c.yield(data) }
            c.finish()
        }
    }
}

/// Feeds an async stream to a guest process as its standard input.
struct ChannelStream: ReaderStream {
    let data: AsyncStream<Data>
    func stream() -> AsyncStream<Data> { data }
}

/// Feeds a host file handle to a guest process as its standard input.
struct HandleStream: ReaderStream {
    let handle: FileHandle
    func stream() -> AsyncStream<Data> {
        AsyncStream { c in
            handle.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; c.finish() } else { c.yield(d) }
            }
            c.onTermination = { _ in handle.readabilityHandler = nil }
        }
    }
}

/// A value set once by whichever side gets there first; `value` waits for it.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var done = false
    private var waiters: [CheckedContinuation<T, Never>] = []

    func resolve(_ v: T) {
        let ws: [CheckedContinuation<T, Never>] = lock.withLock {
            guard !done else { return [] }
            done = true; result = v
            defer { waiters = [] }
            return waiters
        }
        for w in ws { w.resume(returning: v) }
    }

    var value: T {
        get async {
            await withCheckedContinuation { c in
                let ready: T? = lock.withLock {
                    if done { return result }
                    waiters.append(c)
                    return nil
                }
                if let ready { c.resume(returning: ready) }
            }
        }
    }
}

/// How a bounded operation ended.
enum Bounded<T: Sendable>: Sendable {
    case done(T)
    case failed(String)
    /// The time ran out, or the surrounding task was cancelled first.
    case expired

    var value: T? { if case .done(let v) = self { return v } else { return nil } }
    var finished: Bool { if case .expired = self { return false } else { return true } }
}

/// Run `op` for at most `seconds`. Cancelling the surrounding task ends the wait at once.
func withDeadline<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    await withTaskGroup(of: Bounded<T>.self) { group in
        group.addTask {
            do { return .done(try await op()) } catch { return .failed(String(describing: error)) }
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(seconds))
            return .expired
        }
        let first = await group.next() ?? .expired
        group.cancelAll()
        return first
    }
}

/// `withDeadline` for cleanup: it runs to its own deadline even when the caller was cancelled.
func shielded<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    await Task.detached { await withDeadline(seconds, op) }.value
}
