import Foundation
#if canImport(Metal)
import Metal
#endif

/// Keeps an Apple-silicon Mac out of its idle power state while a tape is written.
///
/// Measured on a Mac mini M2 with a SAS adapter in a Thunderbolt enclosure and two LTO-8 drives:
/// with the GPU idle, the adapter fetches the data to write from the Mac's memory at about
/// 180 MB/s, whatever the block size, the source or the load on the processor, and the drive
/// settles on a slow tape speed (164 MB/s written). As soon as the GPU works — any work, however
/// small, as long as it keeps coming — the adapter fetches at about 265 MB/s and the drive runs
/// the tape faster (258 MB/s written). Reading is not affected: the adapter writes to memory at
/// the drive's full speed either way.
///
/// So while a session writes, one background thread runs a tiny Metal kernel over a 64 × 64
/// texture, over and over (about a fifth of one core, the GPU barely loaded). Where there is no
/// Metal device, or the Mac is not Apple silicon, it does nothing.
public final class FullSpeedHold: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var done: DispatchSemaphore?

    public init() {}

    /// True where a hold does something.
    public static var isSupported: Bool {
        #if arch(arm64) && canImport(Metal)
        return MTLCreateSystemDefaultDevice() != nil
        #else
        return false
        #endif
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Starts the hold. False when there is nothing to hold with, or it already runs.
    @discardableResult
    public func start() -> Bool {
        #if arch(arm64) && canImport(Metal)
        lock.lock()
        if running { lock.unlock(); return false }
        guard let device = MTLCreateSystemDefaultDevice(), let work = Work(device) else { lock.unlock(); return false }
        running = true
        let finished = DispatchSemaphore(value: 0)
        done = finished
        lock.unlock()
        let thread = Thread { [self] in
            while isRunning { autoreleasepool { work.pass() } }
            finished.signal()
        }
        thread.name = "replica.tape.full-speed"
        thread.qualityOfService = .userInitiated
        thread.start()
        return true
        #else
        return false
        #endif
    }

    /// Stops the hold and waits for its thread to end.
    public func stop() {
        lock.lock()
        let finished = done
        running = false
        done = nil
        lock.unlock()
        _ = finished?.wait(timeout: .now() + 5)
    }

    deinit { stop() }

    #if arch(arm64) && canImport(Metal)
    /// One pass: the kernel over the texture, and wait for the GPU to finish it.
    private final class Work {
        let queue: MTLCommandQueue
        let pipeline: MTLComputePipelineState
        var a: MTLTexture, b: MTLTexture
        static let side = 64
        static let kernel = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void hold(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::write> b [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
            float4 v = a.read(gid);
            for (int i = 0; i < 24; i++) v = fract(v * 1.618f + sin(v.yzwx * 12.9898f) * 0.5f);
            b.write(v, gid);
        }
        """

        init?(_ device: MTLDevice) {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: Self.side, height: Self.side, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: Self.kernel, options: nil),
                  let function = library.makeFunction(name: "hold"),
                  let pipeline = try? device.makeComputePipelineState(function: function),
                  let a = device.makeTexture(descriptor: d), let b = device.makeTexture(descriptor: d) else { return nil }
            self.queue = queue; self.pipeline = pipeline; self.a = a; self.b = b
        }

        func pass() {
            guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
                Thread.sleep(forTimeInterval: 0.01)   // the GPU is unavailable for a moment: do not spin
                return
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(a, index: 0)
            encoder.setTexture(b, index: 1)
            let w = pipeline.threadExecutionWidth, h = max(pipeline.maxTotalThreadsPerThreadgroup / w, 1)
            encoder.dispatchThreadgroups(MTLSize(width: (Self.side + w - 1) / w, height: (Self.side + h - 1) / h, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
            encoder.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            swap(&a, &b)
        }
    }
    #endif
}
