import Accelerate
import Foundation

/// Windowed-sinc FIR design.
public enum FIRDesign {
    /// Kaiser-window lowpass. Edges are in Hz.
    /// - Parameters:
    ///   - passEdge: end of the passband.
    ///   - stopEdge: start of the stopband (must be > passEdge).
    ///   - attenuation: stopband attenuation in dB.
    public static func lowpass(
        sampleRate: Double,
        passEdge: Double,
        stopEdge: Double,
        attenuation: Double = 60,
        maxTaps: Int = 1023
    ) -> [Float] {
        let cutoff = (passEdge + stopEdge) / 2 / sampleRate
        let transition = max((stopEdge - passEdge) / sampleRate, 1e-4)
        var count = Int(ceil((attenuation - 8) / (2.285 * 2 * Double.pi * transition))) + 1
        count = min(max(count, 15), maxTaps)
        if count % 2 == 0 { count += 1 }

        let beta: Double
        if attenuation > 50 {
            beta = 0.1102 * (attenuation - 8.7)
        } else if attenuation >= 21 {
            beta = 0.5842 * pow(attenuation - 21, 0.4) + 0.07886 * (attenuation - 21)
        } else {
            beta = 0
        }

        let middle = Double(count - 1) / 2
        let i0Beta = besselI0(beta)
        var taps = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let x = Double(i) - middle
            let sinc = x == 0 ? 2 * cutoff : sin(2 * Double.pi * cutoff * x) / (Double.pi * x)
            let r = x / middle
            let window = besselI0(beta * sqrt(max(0, 1 - r * r))) / i0Beta
            taps[i] = sinc * window
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }

    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        let y = x * x / 4
        for k in 1..<64 {
            term *= y / Double(k * k)
            sum += term
            if term < 1e-14 * sum { break }
        }
        return sum
    }
}

/// Complex FIR filter + integer decimator (real taps), backed by `vDSP_zrdesamp`.
public final class ComplexFIRDecimator {
    public let factor: Int
    private let taps: [Float]
    private var bufferRe: [Float]
    private var bufferIm: [Float]

    public init(taps: [Float], factor: Int) {
        self.taps = taps
        self.factor = max(1, factor)
        bufferRe = [Float](repeating: 0, count: taps.count - 1)
        bufferIm = [Float](repeating: 0, count: taps.count - 1)
    }

    public func process(re: [Float], im: [Float], outRe: inout [Float], outIm: inout [Float]) {
        bufferRe.append(contentsOf: re)
        bufferIm.append(contentsOf: im)
        let tapCount = taps.count
        guard bufferRe.count >= tapCount else {
            outRe.removeAll(keepingCapacity: true)
            outIm.removeAll(keepingCapacity: true)
            return
        }
        let outputCount = (bufferRe.count - tapCount) / factor + 1
        if outRe.count != outputCount {
            outRe = [Float](repeating: 0, count: outputCount)
            outIm = [Float](repeating: 0, count: outputCount)
        }
        bufferRe.withUnsafeMutableBufferPointer { ar in
            bufferIm.withUnsafeMutableBufferPointer { ai in
                outRe.withUnsafeMutableBufferPointer { cr in
                    outIm.withUnsafeMutableBufferPointer { ci in
                        taps.withUnsafeBufferPointer { f in
                            var input = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
                            var output = DSPSplitComplex(realp: cr.baseAddress!, imagp: ci.baseAddress!)
                            vDSP_zrdesamp(&input, vDSP_Stride(factor), f.baseAddress!, &output,
                                          vDSP_Length(outputCount), vDSP_Length(tapCount))
                        }
                    }
                }
            }
        }
        let consumed = outputCount * factor
        bufferRe.removeFirst(consumed)
        bufferIm.removeFirst(consumed)
    }
}

/// Real FIR filter + integer decimator, backed by `vDSP_desamp`.
public final class RealFIRDecimator {
    public let factor: Int
    private let taps: [Float]
    private var buffer: [Float]

    public init(taps: [Float], factor: Int) {
        self.taps = taps
        self.factor = max(1, factor)
        buffer = [Float](repeating: 0, count: taps.count - 1)
    }

    public func process(_ input: [Float]) -> [Float] {
        buffer.append(contentsOf: input)
        let tapCount = taps.count
        guard buffer.count >= tapCount else { return [] }
        let outputCount = (buffer.count - tapCount) / factor + 1
        var output = [Float](repeating: 0, count: outputCount)
        buffer.withUnsafeBufferPointer { a in
            taps.withUnsafeBufferPointer { f in
                output.withUnsafeMutableBufferPointer { c in
                    vDSP_desamp(a.baseAddress!, vDSP_Stride(factor), f.baseAddress!, c.baseAddress!,
                                vDSP_Length(outputCount), vDSP_Length(tapCount))
                }
            }
        }
        buffer.removeFirst(outputCount * factor)
        return output
    }
}

/// Numerically controlled oscillator mixer: moves a component at `shiftHz` down to 0 Hz.
public final class FrequencyShifter {
    private var phase: Double = 0
    private var phaseBuffer: [Float] = []
    private var cosBuffer: [Float] = []
    private var sinBuffer: [Float] = []

    public init() {}

    public func process(re: inout [Float], im: inout [Float], shiftHz: Double, sampleRate: Double) {
        let count = re.count
        guard count > 0, shiftHz != 0 else { return }
        if phaseBuffer.count != count {
            phaseBuffer = [Float](repeating: 0, count: count)
            cosBuffer = [Float](repeating: 0, count: count)
            sinBuffer = [Float](repeating: 0, count: count)
        }
        let step = -2 * Double.pi * shiftHz / sampleRate
        var p = phase
        phaseBuffer.withUnsafeMutableBufferPointer { buf in
            for i in 0..<count {
                buf[i] = Float(p)
                p += step
                if p > Double.pi { p -= 2 * Double.pi } else if p < -Double.pi { p += 2 * Double.pi }
            }
        }
        phase = p
        var n = Int32(count)
        vvsincosf(&sinBuffer, &cosBuffer, phaseBuffer, &n)

        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { q in
                cosBuffer.withUnsafeBufferPointer { c in
                    sinBuffer.withUnsafeBufferPointer { s in
                        for i in 0..<count {
                            let a = r[i], b = q[i]
                            r[i] = a * c[i] - b * s[i]
                            q[i] = a * s[i] + b * c[i]
                        }
                    }
                }
            }
        }
    }
}

/// Second-order IIR section (RBJ cookbook), transposed direct form II.
public struct Biquad {
    var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    var z1: Float = 0, z2: Float = 0

    public static func lowpass(frequency: Double, q: Double = 0.7071, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let cosw = cos(w)
        let a0 = 1 + alpha
        return Biquad(
            b0: Float((1 - cosw) / 2 / a0), b1: Float((1 - cosw) / a0), b2: Float((1 - cosw) / 2 / a0),
            a1: Float(-2 * cosw / a0), a2: Float((1 - alpha) / a0)
        )
    }

    public static func highpass(frequency: Double, q: Double = 0.7071, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let cosw = cos(w)
        let a0 = 1 + alpha
        return Biquad(
            b0: Float((1 + cosw) / 2 / a0), b1: Float(-(1 + cosw) / a0), b2: Float((1 + cosw) / 2 / a0),
            a1: Float(-2 * cosw / a0), a2: Float((1 - alpha) / a0)
        )
    }

    public mutating func process(_ x: inout [Float]) {
        var s1 = z1, s2 = z2
        let b0 = b0, b1 = b1, b2 = b2, a1 = a1, a2 = a2
        x.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count {
                let input = buf[i]
                let output = b0 * input + s1
                s1 = b1 * input - a1 * output + s2
                s2 = b2 * input - a2 * output
                buf[i] = output
            }
        }
        z1 = s1
        z2 = s2
    }
}

/// Single-pole FM de-emphasis (50 µs in China/Europe, 75 µs in the Americas).
public struct Deemphasis {
    private let alpha: Float
    private var state: Float = 0

    public init(tau: Double, sampleRate: Double) {
        alpha = Float(1 - exp(-1 / (sampleRate * tau)))
    }

    public mutating func process(_ x: inout [Float]) {
        var y = state
        let a = alpha
        x.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count {
                y += a * (buf[i] - y)
                buf[i] = y
            }
        }
        state = y
    }
}

/// Removes the DC component (AM carrier) with a slow single-pole tracker.
public struct DCBlocker {
    private let alpha: Float
    private var mean: Float = 0

    public init(timeConstant: Double, sampleRate: Double) {
        alpha = Float(1 / (timeConstant * sampleRate))
    }

    public mutating func process(_ x: inout [Float]) {
        var m = mean
        let a = alpha
        x.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count {
                m += a * (buf[i] - m)
                buf[i] -= m
            }
        }
        mean = m
    }
}

/// Peak-tracking automatic gain control for AM / SSB / CW audio, with a noise-floor knee
/// so empty channels settle to a soft murmur instead of being amplified to full volume.
public struct AGC {
    private var peak: Float = 1e-4
    private var gain: Float = 1
    private let target: Float
    private let noiseTarget: Float
    private let attack: Float
    private let decay: Float
    private let maxGain: Float

    public init(
        sampleRate: Double,
        target: Float = 0.35,
        noiseTarget: Float = 0.025,
        decaySeconds: Double = 0.6,
        maxGain: Float = 4_000
    ) {
        self.target = target
        self.noiseTarget = noiseTarget
        self.attack = Float(1 - exp(-1 / (0.002 * sampleRate)))
        self.decay = Float(exp(-1 / (decaySeconds * sampleRate)))
        self.maxGain = maxGain
    }

    public mutating func process(_ x: inout [Float], noiseRms: Float = 0) {
        var p = peak, g = gain
        let target = target, attack = attack, decay = decay
        let gainCap: Float = noiseRms > 1e-7 ? min(maxGain, noiseTarget / noiseRms) : maxGain
        let smooth: Float = 0.002
        x.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count {
                let a = abs(buf[i])
                if a > p { p += (a - p) * attack } else { p *= decay }
                p = max(p, 1e-7)
                let desired = min(target / p, gainCap)
                g += (desired - g) * (desired < g ? 0.05 : smooth)
                buf[i] = max(-1, min(1, buf[i] * g))
            }
        }
        peak = p
        gain = g
    }
}
