import Accelerate
import Foundation

/// Quadrature FM discriminator: output = phase difference between successive samples × scale.
public final class FMDemodulator {
    private var lastRe: Float = 1
    private var lastIm: Float = 0
    private var x: [Float] = []
    private var y: [Float] = []

    public init() {}

    /// - Parameter scale: typically `sampleRate / (2π · peakDeviation)`, so full deviation → ±1.
    public func process(re: [Float], im: [Float], scale: Float) -> [Float] {
        let count = re.count
        guard count > 0 else { return [] }
        if x.count != count {
            x = [Float](repeating: 0, count: count)
            y = [Float](repeating: 0, count: count)
        }
        var pr = lastRe, pi = lastIm
        re.withUnsafeBufferPointer { r in
            im.withUnsafeBufferPointer { q in
                x.withUnsafeMutableBufferPointer { xb in
                    y.withUnsafeMutableBufferPointer { yb in
                        for i in 0..<count {
                            let a = r[i], b = q[i]
                            xb[i] = a * pr + b * pi
                            yb[i] = b * pr - a * pi
                            pr = a
                            pi = b
                        }
                    }
                }
            }
        }
        lastRe = pr
        lastIm = pi

        var output = [Float](repeating: 0, count: count)
        var n = Int32(count)
        vvatan2f(&output, y, x, &n)
        var s = scale
        output.withUnsafeMutableBufferPointer { o in
            vDSP_vsmul(o.baseAddress!, 1, &s, o.baseAddress!, 1, vDSP_Length(count))
        }
        return output
    }
}

/// FM broadcast stereo decoder operating on the composite (MPX) signal.
///
/// The 19 kHz pilot is isolated with a linear-phase FIR bandpass (so the loud L+R audio and the
/// 38 kHz subcarrier cannot bias the phase detector), then a type-2 PLL locks to it. The MPX is
/// delayed by the filter's group delay so that the regenerated subcarrier sin(2φ) lines up with it.
/// Outputs L+R and L−R at the MPX sample rate.
public final class StereoDecoder {
    public private(set) var isLocked = false
    public private(set) var pilotLevel: Double = 0

    private let sampleRate: Double
    private let omega0: Double
    private var omega: Double
    private var phi: Double = 0
    private var iAvg: Double = 0
    private var qAvg: Double = 0
    private let kp: Double
    private let ki: Double
    private let avgAlpha: Double
    private let maxOffset: Double
    private let pilotFilter: RealFIRDecimator
    private var delayLine: [Float]

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        omega0 = 2 * Double.pi * 19_000 / sampleRate
        omega = omega0
        // Loop natural frequency ~30 Hz, damping 0.707, phase detector gain 0.5.
        let wn = 2 * Double.pi * 30 / sampleRate
        kp = 2 * 0.707 * wn / 0.5
        ki = wn * wn / 0.5
        avgAlpha = 1 / (0.01 * sampleRate)
        maxOffset = 2 * Double.pi * 60 / sampleRate

        // Bandpass 18.5–19.5 kHz, stopbands below 16.5 kHz and above 21.5 kHz.
        let prototype = FIRDesign.lowpass(sampleRate: sampleRate, passEdge: 500, stopEdge: 2_500)
        let middle = Double(prototype.count - 1) / 2
        let bandpass = prototype.enumerated().map { k, h in
            Float(2 * Double(h) * cos(2 * Double.pi * 19_000 * (Double(k) - middle) / sampleRate))
        }
        pilotFilter = RealFIRDecimator(taps: bandpass, factor: 1)
        delayLine = [Float](repeating: 0, count: (bandpass.count - 1) / 2)
    }

    public func process(mpx: [Float], sum: inout [Float], diff: inout [Float]) {
        let count = mpx.count
        let pilot = pilotFilter.process(mpx)
        delayLine.append(contentsOf: mpx)
        let delayed = Array(delayLine.prefix(count))
        delayLine.removeFirst(count)
        guard pilot.count == count else { return }

        if sum.count != count {
            sum = [Float](repeating: 0, count: count)
            diff = [Float](repeating: 0, count: count)
        }
        var phi = phi, omega = omega, iAvg = iAvg, qAvg = qAvg
        let kp = kp, ki = ki, a = avgAlpha, omega0 = omega0, maxOffset = maxOffset
        let twoPi = 2 * Double.pi

        pilot.withUnsafeBufferPointer { p in
            delayed.withUnsafeBufferPointer { m in
                sum.withUnsafeMutableBufferPointer { s in
                    diff.withUnsafeMutableBufferPointer { d in
                        for i in 0..<count {
                            let x = Double(p[i])
                            let sp = sin(phi), cp = cos(phi)
                            iAvg += a * (x * sp - iAvg)
                            qAvg += a * (x * cp - qAvg)
                            let amplitude = 2 * sqrt(iAvg * iAvg + qAvg * qAvg)
                            var error = amplitude > 1e-6 ? (x * cp) / amplitude : 0
                            error = max(-1, min(1, error))

                            s[i] = m[i]
                            d[i] = m[i] * Float(4 * sp * cp) // mpx · 2·sin(2φ)

                            phi += omega + kp * error
                            omega += ki * error
                            omega = min(max(omega, omega0 - maxOffset), omega0 + maxOffset)
                            if phi > twoPi { phi -= twoPi }
                        }
                    }
                }
            }
        }

        self.phi = phi
        self.omega = omega
        self.iAvg = iAvg
        self.qAvg = qAvg

        let magnitude = sqrt(iAvg * iAvg + qAvg * qAvg)
        pilotLevel = 2 * magnitude
        let coherence = magnitude > 1e-9 ? iAvg / magnitude : 0
        if isLocked {
            isLocked = coherence > 0.8 && pilotLevel > 0.015
        } else {
            isLocked = coherence > 0.95 && pilotLevel > 0.025
        }
    }
}
