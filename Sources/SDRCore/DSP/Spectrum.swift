import Accelerate
import Foundation

/// Averaged power spectrum of the raw I/Q stream (full tuner bandwidth).
public final class SpectrumAnalyzer {
    /// Equivalent noise bandwidth (in bins) of the 4-term Blackman-Harris window.
    public static let windowENBW: Double = 2.00435

    public let fftSize: Int
    public var averaging: Float = 0.5
    public var framesPerSecond: Double = 30
    public var maxTransformsPerFrame = 8

    private let setup: vDSP_DFT_Setup
    private let window: [Float]
    private let normalization: Float
    private var pendingRe: [Float] = []
    private var pendingIm: [Float] = []
    private var workRe: [Float]
    private var workIm: [Float]
    private var outRe: [Float]
    private var outIm: [Float]
    private var magnitudes: [Float]
    private var accumulated: [Float]
    private var smoothed: [Float] = []
    private var transformCount = 0
    private var samplesSinceFrame = 0

    public init(fftSize: Int) {
        self.fftSize = fftSize
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD) else {
            fatalError("Unsupported FFT size \(fftSize)")
        }
        self.setup = setup
        // Blackman-Harris window: low leakage so weak signals next to strong ones stay visible.
        var w = [Float](repeating: 0, count: fftSize)
        let n = Double(fftSize - 1)
        for i in 0..<fftSize {
            let x = 2 * Double.pi * Double(i) / n
            w[i] = Float(0.35875 - 0.48829 * cos(x) + 0.14128 * cos(2 * x) - 0.01168 * cos(3 * x))
        }
        window = w
        let gain = w.reduce(0, +)
        normalization = 1 / (gain * gain)
        workRe = [Float](repeating: 0, count: fftSize)
        workIm = [Float](repeating: 0, count: fftSize)
        outRe = [Float](repeating: 0, count: fftSize)
        outIm = [Float](repeating: 0, count: fftSize)
        magnitudes = [Float](repeating: 0, count: fftSize)
        accumulated = [Float](repeating: 0, count: fftSize)
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    /// Clears buffered samples and exponential smoothing (call after changing hardware centre frequency).
    public func resetSmoothing() {
        pendingRe.removeAll(keepingCapacity: true)
        pendingIm.removeAll(keepingCapacity: true)
        vDSP_vclr(&accumulated, 1, vDSP_Length(fftSize))
        smoothed.removeAll(keepingCapacity: true)
        transformCount = 0
        samplesSinceFrame = 0
    }

    /// Feeds samples; returns a new spectrum frame (dBFS, DC in the middle) when one is due.
    public func feed(re: [Float], im: [Float], sampleRate: Double) -> [Float]? {
        pendingRe.append(contentsOf: re)
        pendingIm.append(contentsOf: im)
        samplesSinceFrame += re.count

        var offset = 0
        let n = fftSize
        while pendingRe.count - offset >= n {
            if transformCount < maxTransformsPerFrame {
                transform(at: offset)
                transformCount += 1
            }
            offset += n
        }
        if offset > 0 {
            pendingRe.removeFirst(offset)
            pendingIm.removeFirst(offset)
        }

        let samplesPerFrame = Int(sampleRate / framesPerSecond)
        guard samplesSinceFrame >= samplesPerFrame, transformCount > 0 else { return nil }
        samplesSinceFrame = 0

        var scale = normalization / Float(transformCount)
        var power = [Float](repeating: 0, count: n)
        vDSP_vsmul(accumulated, 1, &scale, &power, 1, vDSP_Length(n))
        vDSP_vclr(&accumulated, 1, vDSP_Length(n))
        transformCount = 0

        if smoothed.count == n {
            let a = max(0, min(0.95, averaging))
            var keep = a
            var take = 1 - a
            var scaledOld = [Float](repeating: 0, count: n)
            vDSP_vsmul(smoothed, 1, &keep, &scaledOld, 1, vDSP_Length(n))
            vDSP_vsma(power, 1, &take, scaledOld, 1, &smoothed, 1, vDSP_Length(n))
        } else {
            smoothed = power
        }

        // dB + fftshift so index 0 = centre − fs/2.
        var db = [Float](repeating: 0, count: n)
        let half = n / 2
        for i in 0..<n {
            db[(i + half) % n] = 10 * log10f(smoothed[i] + 1e-20)
        }
        // Hide the RTL2832 DC spike.
        db[half] = (db[half - 1] + db[half + 1]) / 2
        return db
    }

    private func transform(at offset: Int) {
        let n = fftSize
        pendingRe.withUnsafeBufferPointer { r in
            vDSP_vmul(r.baseAddress! + offset, 1, window, 1, &workRe, 1, vDSP_Length(n))
        }
        pendingIm.withUnsafeBufferPointer { q in
            vDSP_vmul(q.baseAddress! + offset, 1, window, 1, &workIm, 1, vDSP_Length(n))
        }
        vDSP_DFT_Execute(setup, workRe, workIm, &outRe, &outIm)
        outRe.withUnsafeMutableBufferPointer { r in
            outIm.withUnsafeMutableBufferPointer { q in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: q.baseAddress!)
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(n))
            }
        }
        accumulated.withUnsafeMutableBufferPointer { acc in
            vDSP_vadd(acc.baseAddress!, 1, magnitudes, 1, acc.baseAddress!, 1, vDSP_Length(n))
        }
    }
}

/// Thread-safe hand-off of spectrum frames from the DSP thread to the UI.
public final class SpectrumStore: @unchecked Sendable {
    public struct Frame: Sendable {
        public let db: [Float]
        public let centerFrequency: Double
        public let sampleRate: Double
        public let id: UInt64
    }

    private let lock = NSLock()
    private var latest: Frame?
    private var rows: [[Float]] = []
    private var nextID: UInt64 = 0
    private let maxPendingRows = 120

    public init() {}

    public func push(db: [Float], centerFrequency: Double, sampleRate: Double) {
        lock.lock()
        nextID += 1
        latest = Frame(db: db, centerFrequency: centerFrequency, sampleRate: sampleRate, id: nextID)
        rows.append(db)
        if rows.count > maxPendingRows { rows.removeFirst(rows.count - maxPendingRows) }
        lock.unlock()
    }

    public func latestFrame() -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// Returns (and clears) the rows produced since the last call — used by the waterfall.
    public func takeRows() -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        let out = rows
        rows.removeAll(keepingCapacity: true)
        return out
    }

    public func reset() {
        lock.lock()
        latest = nil
        rows.removeAll()
        lock.unlock()
    }
}
