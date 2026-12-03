import Accelerate
import Foundation

/// Runtime-adjustable demodulator settings.
public struct RadioConfig: Equatable, Sendable {
    public var mode: DemodMode = .wfm
    public var bandwidth: Double = 200_000
    /// Hardware centre frequency (informational: tags spectrum frames).
    public var centerFrequency: Double = 97_900_000
    /// Tuned frequency minus hardware centre frequency, in Hz.
    public var offset: Double = 300_000
    /// Squelch threshold in dBFS; `nil` = manual dBFS squelch off.
    public var squelchDb: Double? = nil
    /// Smart auto-squelch threshold in dB above the estimated channel noise floor; `nil` = off.
    public var squelchSNR: Double? = nil
    public var stereo: Bool = true
    /// High-pass NFM audio at 300 Hz to remove CTCSS sub-tones.
    public var ctcssFilter: Bool = true
    public var cwPitch: Double = 700
    public var deemphasisTau: Double = 50e-6
    public var fftSize: Int = 4096
    public var spectrumAveraging: Float = 0.5

    public init() {}
}

public struct RadioStats: Sendable {
    public var levelDb: Double = -120
    public var noiseFloorDb: Double = -120
    public var snrDb: Double = 0
    public var squelchOpen: Bool = true
    public var stereoLocked: Bool = false
    /// Fraction of real time spent in DSP (0.05 = 5 %).
    public var dspLoad: Double = 0
    /// Fraction of ADC samples at the rails (0 or 255) — > 0.1 % means the gain is too high.
    public var clipping: Double = 0

    public init() {}
}

/// Complete receive chain: u8 I/Q → spectrum + channel selection → demodulation → 48 kHz stereo audio.
///
/// ```
/// fs (0.96–2.4 MS/s) ─┬─ FFT ──────────────────────────────▶ spectrum frames
///                     └─ NCO shift ─ FIR↓ ─▶ 240 kHz IF
///                          WFM: FM disc ─ stereo PLL ─ FIR↓5 ─ de-emphasis ─▶ 48 kHz
///                          narrow: FIR↓5 (channel filter) ─▶ 48 kHz ─ NFM / AM / SSB / CW
/// ```
public final class RadioPipeline: @unchecked Sendable {
    public static let intermediateRate: Double = 240_000
    public static let audioRate: Double = 48_000
    public static let supportedSampleRates: [Double] = [960_000, 1_440_000, 1_920_000, 2_400_000]

    public let sampleRate: Double
    public let spectrumStore: SpectrumStore
    /// Interleaved stereo float samples at 48 kHz. Called on the DSP thread.
    public var audioHandler: (([Float]) -> Void)?

    private let lock = NSLock()
    private var pendingConfig: RadioConfig
    private var config: RadioConfig
    private var needsRebuild = true
    private var currentStats = RadioStats()

    // Chain state (DSP thread only)
    private let stage1Factor: Int
    private var analyzer: SpectrumAnalyzer
    private let shifter = FrequencyShifter()
    private var stage1: ComplexFIRDecimator!
    private var stage2: ComplexFIRDecimator?
    private let fm = FMDemodulator()
    private var stereoDecoder: StereoDecoder!
    private var sumDecimator: RealFIRDecimator!
    private var diffDecimator: RealFIRDecimator!
    private var deemphasisLeft = Deemphasis(tau: 50e-6, sampleRate: 48_000)
    private var deemphasisRight = Deemphasis(tau: 50e-6, sampleRate: 48_000)
    private var nfmLowpass: [Biquad] = []
    private var nfmHighpass: [Biquad] = []
    private var dcBlocker = DCBlocker(timeConstant: 0.05, sampleRate: 48_000)
    private var agc = AGC(sampleRate: 48_000)
    private var ssbFilter: ComplexFIRDecimator?
    private let ssbShiftIn = FrequencyShifter()
    private let ssbShiftOut = FrequencyShifter()

    private var levelDb: Double = -120
    private var noiseFloorDb: Double = -95
    private var hasNoiseEstimate = false
    private var channelNoiseRatio: Double = 0.01
    private var squelchOpen = true
    private var squelchHang = 0

    // Scratch buffers
    private var re: [Float] = []
    private var im: [Float] = []
    private var ifRe: [Float] = []
    private var ifIm: [Float] = []
    private var chRe: [Float] = []
    private var chIm: [Float] = []
    private var sum: [Float] = []
    private var diff: [Float] = []

    public init(sampleRate: Double, config: RadioConfig, spectrumStore: SpectrumStore) {
        precondition(
            (sampleRate / Self.intermediateRate).rounded() * Self.intermediateRate == sampleRate,
            "sample rate must be a multiple of 240 kHz"
        )
        self.sampleRate = sampleRate
        self.spectrumStore = spectrumStore
        self.pendingConfig = config
        self.config = config
        stage1Factor = Int(sampleRate / Self.intermediateRate)
        analyzer = SpectrumAnalyzer(fftSize: config.fftSize)
    }

    // MARK: - Control (any thread)

    public func update(_ change: (inout RadioConfig) -> Void) {
        lock.lock()
        change(&pendingConfig)
        lock.unlock()
    }

    public var stats: RadioStats {
        lock.lock()
        defer { lock.unlock() }
        return currentStats
    }

    // MARK: - Processing (DSP thread)

    public func process(bytes: UnsafePointer<UInt8>, count: Int) {
        let n = count / 2
        guard n > 0 else { return }
        var railed = 0
        for i in 0..<count where bytes[i] == 0 || bytes[i] == 255 { railed += 1 }
        let clip = Double(railed) / Double(count)
        lock.lock()
        currentStats.clipping = currentStats.clipping * 0.8 + clip * 0.2
        lock.unlock()
        if re.count != n {
            re = [Float](repeating: 0, count: n)
            im = [Float](repeating: 0, count: n)
        }
        var offset: Float = -127.4
        var scale: Float = 1 / 128
        re.withUnsafeMutableBufferPointer { r in
            vDSP_vfltu8(bytes, 2, r.baseAddress!, 1, vDSP_Length(n))
            vDSP_vsadd(r.baseAddress!, 1, &offset, r.baseAddress!, 1, vDSP_Length(n))
            vDSP_vsmul(r.baseAddress!, 1, &scale, r.baseAddress!, 1, vDSP_Length(n))
        }
        im.withUnsafeMutableBufferPointer { q in
            vDSP_vfltu8(bytes + 1, 2, q.baseAddress!, 1, vDSP_Length(n))
            vDSP_vsadd(q.baseAddress!, 1, &offset, q.baseAddress!, 1, vDSP_Length(n))
            vDSP_vsmul(q.baseAddress!, 1, &scale, q.baseAddress!, 1, vDSP_Length(n))
        }
        process(re: re, im: im)
    }

    /// Processes normalised complex samples (±1 full scale). Exposed for tests.
    public func process(re inputRe: [Float], im inputIm: [Float]) {
        let start = CFAbsoluteTimeGetCurrent()
        syncConfig()

        analyzer.averaging = config.spectrumAveraging
        if let frame = analyzer.feed(re: inputRe, im: inputIm, sampleRate: sampleRate) {
            spectrumStore.push(db: frame, centerFrequency: config.centerFrequency, sampleRate: sampleRate)
            updateNoiseFloor(from: frame)
        }

        var shiftedRe = inputRe
        var shiftedIm = inputIm
        shifter.process(re: &shiftedRe, im: &shiftedIm, shiftHz: config.offset, sampleRate: sampleRate)
        stage1.process(re: shiftedRe, im: shiftedIm, outRe: &ifRe, outIm: &ifIm)

        let (left, right, power) = demodulate()
        updateSquelch(power: power, samples: left.count)

        var stereo = [Float](repeating: 0, count: left.count * 2)
        if squelchOpen {
            stereo.withUnsafeMutableBufferPointer { out in
                for i in 0..<left.count {
                    out[2 * i] = left[i]
                    out[2 * i + 1] = right[i]
                }
            }
        }
        if !stereo.isEmpty { audioHandler?(stereo) }

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let blockDuration = Double(inputRe.count) / sampleRate
        let snr = hasNoiseEstimate ? max(-20, levelDb - noiseFloorDb) : 0
        lock.lock()
        currentStats.levelDb = levelDb
        currentStats.noiseFloorDb = noiseFloorDb
        currentStats.snrDb = snr
        currentStats.squelchOpen = squelchOpen
        currentStats.stereoLocked = config.mode == .wfm && config.stereo && (stereoDecoder?.isLocked ?? false)
        currentStats.dspLoad = currentStats.dspLoad * 0.9 + (elapsed / blockDuration) * 0.1
        lock.unlock()
    }

    // MARK: - Internals

    private func syncConfig() {
        lock.lock()
        let next = pendingConfig
        lock.unlock()
        if next.mode != config.mode || next.bandwidth != config.bandwidth || next.cwPitch != config.cwPitch
            || next.deemphasisTau != config.deemphasisTau {
            needsRebuild = true
        }
        if next.fftSize != analyzer.fftSize {
            analyzer = SpectrumAnalyzer(fftSize: next.fftSize)
            hasNoiseEstimate = false
        } else if abs(next.centerFrequency - config.centerFrequency) > 1 {
            analyzer.resetSmoothing()
            hasNoiseEstimate = false
        }
        config = next
        if needsRebuild { rebuild() }
    }

    private func rebuild() {
        needsRebuild = false
        let mode = config.mode
        let bw = min(max(config.bandwidth, mode.bandwidthRange.lowerBound), mode.bandwidthRange.upperBound)
        let ifRate = Self.intermediateRate
        let audioRate = Self.audioRate

        if mode == .wfm {
            let pass = bw / 2
            let stop = min(pass + 40_000, ifRate - pass)
            let taps1 = FIRDesign.lowpass(sampleRate: sampleRate, passEdge: pass, stopEdge: stop)
            stage1 = ComplexFIRDecimator(taps: taps1, factor: stage1Factor)
            channelNoiseRatio = Self.tapEnergy(taps1)
            stage2 = nil
            stereoDecoder = StereoDecoder(sampleRate: ifRate)
            let audioTaps = FIRDesign.lowpass(sampleRate: ifRate, passEdge: 15_000, stopEdge: 18_500)
            sumDecimator = RealFIRDecimator(taps: audioTaps, factor: 5)
            diffDecimator = RealFIRDecimator(taps: audioTaps, factor: 5)
            deemphasisLeft = Deemphasis(tau: config.deemphasisTau, sampleRate: audioRate)
            deemphasisRight = Deemphasis(tau: config.deemphasisTau, sampleRate: audioRate)
        } else {
            // Stage 1: wide anti-alias filter only (anything that would fold into ±30 kHz is removed).
            stage1 = ComplexFIRDecimator(
                taps: FIRDesign.lowpass(sampleRate: sampleRate, passEdge: 30_000, stopEdge: 200_000, attenuation: 70),
                factor: stage1Factor
            )
            let passband = mode.passband(bandwidth: bw)
            let channelEdge: Double
            switch mode {
            case .usb, .lsb, .cw: channelEdge = max(abs(passband.low), abs(passband.high)) + 500
            default: channelEdge = bw / 2
            }
            let stop = channelEdge + max(channelEdge * 0.4, 1_000)
            let taps2 = FIRDesign.lowpass(sampleRate: ifRate, passEdge: channelEdge, stopEdge: stop)
            stage2 = ComplexFIRDecimator(taps: taps2, factor: 5)
            channelNoiseRatio = Self.tapEnergy(taps2) / Double(stage1Factor)
            switch mode {
            case .nfm:
                nfmLowpass = [
                    .lowpass(frequency: 4_000, sampleRate: audioRate),
                    .lowpass(frequency: 4_000, sampleRate: audioRate),
                ]
                nfmHighpass = [
                    .highpass(frequency: 300, sampleRate: audioRate),
                    .highpass(frequency: 300, sampleRate: audioRate),
                ]
            case .am:
                dcBlocker = DCBlocker(timeConstant: 0.05, sampleRate: audioRate)
                agc = AGC(sampleRate: audioRate)
            case .usb, .lsb, .cw:
                let half = (passband.high - passband.low) / 2
                let taps3 = FIRDesign.lowpass(sampleRate: audioRate, passEdge: half, stopEdge: half + 250)
                ssbFilter = ComplexFIRDecimator(taps: taps3, factor: 1)
                channelNoiseRatio = Self.tapEnergy(taps3) / Double(stage1Factor * 5)
                agc = AGC(sampleRate: audioRate)
            case .wfm:
                break
            }
        }
    }

    /// Returns (left, right, channel power) at 48 kHz.
    private func demodulate() -> ([Float], [Float], Float) {
        let mode = config.mode
        let ifRate = Self.intermediateRate
        let audioRate = Self.audioRate

        switch mode {
        case .wfm:
            let power = meanPower(ifRe, ifIm)
            let mpx = fm.process(re: ifRe, im: ifIm, scale: Float(ifRate / (2 * Double.pi * 75_000)))
            var left: [Float]
            var right: [Float]
            if config.stereo {
                stereoDecoder.process(mpx: mpx, sum: &sum, diff: &diff)
                let s = sumDecimator.process(sum)
                let d = diffDecimator.process(diff)
                if stereoDecoder.isLocked && s.count == d.count {
                    left = [Float](repeating: 0, count: s.count)
                    right = [Float](repeating: 0, count: s.count)
                    vDSP_vadd(s, 1, d, 1, &left, 1, vDSP_Length(s.count))
                    vDSP_vsub(d, 1, s, 1, &right, 1, vDSP_Length(s.count)) // right = s − d
                } else {
                    left = s
                    right = s
                }
            } else {
                left = sumDecimator.process(mpx)
                right = left
            }
            deemphasisLeft.process(&left)
            deemphasisRight.process(&right)
            // Headroom: L = (L+R) + (L−R) can exceed full scale on loud, over-deviated stations.
            for i in left.indices { left[i] *= 0.7 }
            for i in right.indices { right[i] *= 0.7 }
            return (left, right, power)

        case .nfm:
            stage2!.process(re: ifRe, im: ifIm, outRe: &chRe, outIm: &chIm)
            let power = meanPower(chRe, chIm)
            let deviation = max(config.bandwidth * 0.2, 1_500)
            var audio = fm.process(re: chRe, im: chIm, scale: Float(audioRate / (2 * Double.pi * deviation)))
            for i in nfmLowpass.indices { nfmLowpass[i].process(&audio) }
            if config.ctcssFilter {
                for i in nfmHighpass.indices { nfmHighpass[i].process(&audio) }
            }
            // Soft de-hiss when squelch is manually disabled on an empty channel.
            if config.squelchSNR == nil, config.squelchDb == nil, hasNoiseEstimate {
                let snr = levelDb - noiseFloorDb
                if snr < 6 {
                    let g = Float(0.18 + 0.82 * max(0, min(1, (snr - 1) / 5)))
                    for i in audio.indices { audio[i] *= g }
                }
            }
            return (audio, audio, power)

        case .am:
            stage2!.process(re: ifRe, im: ifIm, outRe: &chRe, outIm: &chIm)
            let power = meanPower(chRe, chIm)
            var envelope = [Float](repeating: 0, count: chRe.count)
            chRe.withUnsafeMutableBufferPointer { r in
                chIm.withUnsafeMutableBufferPointer { q in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: q.baseAddress!)
                    vDSP_zvabs(&split, 1, &envelope, 1, vDSP_Length(r.count))
                }
            }
            dcBlocker.process(&envelope)
            let noiseRms: Float = hasNoiseEstimate ? Float(pow(10, noiseFloorDb / 20)) * 0.65 : 0
            agc.process(&envelope, noiseRms: noiseRms)
            return (envelope, envelope, power)

        case .usb, .lsb, .cw:
            stage2!.process(re: ifRe, im: ifIm, outRe: &chRe, outIm: &chIm)
            let passband = mode.passband(bandwidth: config.bandwidth)
            let centre = (passband.low + passband.high) / 2
            let pitch = mode == .cw ? config.cwPitch : 0
            var r = chRe
            var q = chIm
            ssbShiftIn.process(re: &r, im: &q, shiftHz: centre, sampleRate: audioRate)
            var fr: [Float] = []
            var fi: [Float] = []
            ssbFilter!.process(re: r, im: q, outRe: &fr, outIm: &fi)
            let power = meanPower(fr, fi)
            ssbShiftOut.process(re: &fr, im: &fi, shiftHz: -(centre + pitch), sampleRate: audioRate)
            let noiseRms: Float = hasNoiseEstimate ? Float(pow(10, noiseFloorDb / 20)) * 0.71 : 0
            agc.process(&fr, noiseRms: noiseRms)
            return (fr, fr, power)
        }
    }

    private func updateNoiseFloor(from frame: [Float]) {
        let n = frame.count
        guard n >= 64 else { return }
        let lo = n / 10
        let hi = n - lo
        let dc = n / 2
        var slice: [Float] = []
        slice.reserveCapacity(hi - lo)
        for i in lo..<hi where abs(i - dc) > 2 {
            slice.append(frame[i])
        }
        guard !slice.isEmpty else { return }
        slice.sort()
        // 20th percentile ignores up to ~75% spectral occupancy; +0.9 dB corrects its bias vs the mean.
        let p20 = Double(slice[slice.count / 5]) + 0.9
        let fftBinRatio = SpectrumAnalyzer.windowENBW / Double(n)
        let estimate = p20 + 10 * log10(max(channelNoiseRatio, 1e-12) / fftBinRatio)
        if hasNoiseEstimate {
            noiseFloorDb = noiseFloorDb * 0.75 + estimate * 0.25
        } else {
            noiseFloorDb = estimate
            hasNoiseEstimate = true
        }
    }

    private func updateSquelch(power: Float, samples: Int) {
        let db = 10 * log10(Double(power) + 1e-20)
        levelDb = levelDb * 0.65 + db * 0.35

        if let snrThreshold = config.squelchSNR {
            guard hasNoiseEstimate else {
                squelchOpen = false
                return
            }
            let snr = levelDb - noiseFloorDb
            if snr >= snrThreshold {
                squelchOpen = true
                squelchHang = Int(Self.audioRate * 0.30)
            } else if snr < snrThreshold - 2.5 {
                squelchHang -= samples
                if squelchHang <= 0 { squelchOpen = false }
            }
            return
        }

        guard let threshold = config.squelchDb else {
            squelchOpen = true
            return
        }
        if levelDb >= threshold {
            squelchOpen = true
            squelchHang = Int(Self.audioRate * 0.25)
        } else if levelDb < threshold - 2 {
            squelchHang -= samples
            if squelchHang <= 0 { squelchOpen = false }
        }
    }

    private static func tapEnergy(_ taps: [Float]) -> Double {
        var sum: Float = 0
        vDSP_svesq(taps, 1, &sum, vDSP_Length(taps.count))
        return Double(sum)
    }

    private func meanPower(_ r: [Float], _ q: [Float]) -> Float {
        guard !r.isEmpty else { return 0 }
        var a: Float = 0
        var b: Float = 0
        vDSP_measqv(r, 1, &a, vDSP_Length(r.count))
        vDSP_measqv(q, 1, &b, vDSP_Length(q.count))
        return a + b
    }
}
