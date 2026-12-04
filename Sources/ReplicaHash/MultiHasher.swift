import Foundation

/// Several hashers fed from one stream. Each algorithm runs on its own thread
/// per chunk, so MD5 next to xxh128 costs wall-clock time only when MD5 is the
/// bottleneck, not the sum of both.
public final class MultiHasher {
    public let algorithms: [HashAlgorithm]
    private let hashers: [StreamingHasher]

    public init(_ algorithms: [HashAlgorithm]) {
        self.algorithms = algorithms
        self.hashers = algorithms.map { $0.makeHasher() }
    }

    /// Feed one chunk. Returns once every hasher has consumed it.
    public func update(_ buffer: UnsafeRawBufferPointer) {
        if hashers.count == 1 { hashers[0].update(buffer); return }
        DispatchQueue.concurrentPerform(iterations: hashers.count) { i in hashers[i].update(buffer) }
    }

    /// Feed one chunk asynchronously into `group`. The buffer must stay valid
    /// until the group is waited on.
    public func update(_ buffer: UnsafeRawBufferPointer, group: DispatchGroup, queue: DispatchQueue) {
        for h in hashers {
            queue.async(group: group) { h.update(buffer) }
        }
    }

    /// One serial queue per algorithm: chunks queued with `updateInOrder` are hashed in the order queued.
    private lazy var serial: [DispatchQueue] = algorithms.map { DispatchQueue(label: "replica.hash.\($0)") }

    /// Feed one chunk asynchronously into `group`, after every chunk fed before it. Several chunks may
    /// be queued at once; each buffer must stay valid until its group is waited on.
    public func updateInOrder(_ buffer: UnsafeRawBufferPointer, group: DispatchGroup) {
        for (h, q) in zip(hashers, serial) {
            q.async(group: group) { h.update(buffer) }
        }
    }

    public func finalize() -> [HashAlgorithm: String] {
        var out: [HashAlgorithm: String] = [:]
        for (a, h) in zip(algorithms, hashers) { out[a] = h.finalize() }
        return out
    }
}

public enum FileHasher {
    /// Hash a file with uncached reads (so a read-back really reads the medium).
    public static func hash(url: URL, algorithms: [HashAlgorithm], bufferSize: Int = 8 << 20,
                            progress: ((Int) -> Void)? = nil,
                            shouldContinue: (() -> Bool)? = nil) throws -> [HashAlgorithm: String] {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)
        let mh = MultiHasher(algorithms)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 4096)
        defer { buf.deallocate() }
        while true {
            if let sc = shouldContinue, !sc() { throw CancellationError() }
            let n = read(fd, buf, bufferSize)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            mh.update(UnsafeRawBufferPointer(start: buf, count: n))
            progress?(n)
        }
        return mh.finalize()
    }
}
