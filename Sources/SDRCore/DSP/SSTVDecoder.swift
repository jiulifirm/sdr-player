import Accelerate
import Foundation

/// Supported Slow-Scan Television (SSTV) modes for satellite and amateur radio image reception.
public enum SSTVMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case pd120 = "PD120"
    case pd180 = "PD180"
    case martinM1 = "Martin M1"
    case martinM2 = "Martin M2"
    case robot36 = "Robot 36"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .pd120: return "国际空间站 ISS 常用 · 640×496 · 126s"
        case .pd180: return "ISS 高画质 · 640×496 · 187s"
        case .martinM1: return "短波/超短波主流 · 320×256 · 114s"
        case .martinM2: return "短波快速 · 320×256 · 58s"
        case .robot36: return "卫星/超短波快传 · 320×240 · 36s"
        }
    }

    public var visCode: UInt8 {
        switch self {
        case .pd120: return 95
        case .pd180: return 96
        case .martinM1: return 44
        case .martinM2: return 40
        case .robot36: return 8
        }
    }

    public static func from(visCode: UInt8) -> SSTVMode? {
        allCases.first { $0.visCode == visCode }
    }

    public var width: Int {
        switch self {
        case .pd120, .pd180: return 640
        case .martinM1, .martinM2, .robot36: return 320
        }
    }

    public var height: Int {
        switch self {
        case .pd120, .pd180: return 496
        case .martinM1, .martinM2: return 256
        case .robot36: return 240
        }
    }

    /// Image rows decoded per sync frame (PD modes send 2 rows per sync pulse).
    public var linesPerFrame: Int {
        switch self {
        case .pd120, .pd180: return 2
        case .martinM1, .martinM2, .robot36: return 1
        }
    }

    public var totalFrames: Int { height / linesPerFrame }

    /// Duration of one sync+scan frame in seconds.
    public var frameDuration: Double {
        switch self {
        case .pd120: return 0.020 + 0.00208 + 4 * 0.121600          // 0.508480 s
        case .pd180: return 0.020 + 0.00208 + 4 * 0.183040          // 0.754240 s
        case .martinM1: return 0.004862 + 0.000572 + 3 * (0.146432 + 0.000572) // 0.446446 s
        case .martinM2: return 0.004862 + 0.000572 + 3 * (0.073216 + 0.000572) // 0.226798 s
        case .robot36: return 0.150                                  // 0.150000 s
        }
    }
}

/// Decoded or partially decoded SSTV image in RGBA8 format.
public struct SSTVFrame: Sendable {
    public let mode: SSTVMode
    public let width: Int
    public let height: Int
    public let completedLines: Int
    public let isComplete: Bool
    /// `width * height * 4` RGBA bytes.
    public let rgba: [UInt8]
}

/// Real-time SSTV audio decoder (48 kHz mono input -> VIS auto-detection -> RGBA image rows).
public final class SSTVDecoder: @unchecked Sendable {
    public static let inputRate: Double = 48_000
    private static let toneRate: Double = 12_000 // after 4x complex bandpass decimation

    /// Called whenever new image rows are decoded, or when a new VIS header starts a frame.
    public var onProgress: ((SSTVFrame) -> Void)?
    /// Called when VIS header detection locks onto a mode.
    public var onHeaderDetected: ((SSTVMode) -> Void)?

    private let lock = NSLock()
    private let decimator: ComplexFIRDecimator
    private var mixPhase: Double = 0
    private var prevRe: Float = 1
    private var prevIm: Float = 0
    private var smoothBox: [Float] = [Float](repeating: 1750, count: 8)
    private var smoothIdx = 0
    private var smoothSum: Float = 1750 * 8

    // VIS search buffer (1.0 s = 12,000 samples at 12 kHz)
    private let visWindow = 12_000
    private var visBuffer: [Float] = []
    private var samplesSinceVISCheck = 0
    private var visCooldown = 0

    // Active frame decoding state
    private var activeMode: SSTVMode?
    private var frameBuffer: [Float] = []
    private var currentFrameIndex = 0
    private var rgba: [UInt8] = []
    private var pendingRobotY: [Float] = []

    public init() {
        // Complex lowpass ±680 Hz around 1750 Hz -> passes 1070..2430 Hz, rejects negative frequencies > 65 dB.
        let taps = FIRDesign.lowpass(sampleRate: Self.inputRate, passEdge: 680, stopEdge: 1_150, attenuation: 65)
        decimator = ComplexFIRDecimator(taps: taps, factor: 4)
    }

    public func reset() {
        lock.lock()
        activeMode = nil
        frameBuffer.removeAll(keepingCapacity: true)
        currentFrameIndex = 0
        rgba.removeAll()
        visBuffer.removeAll(keepingCapacity: true)
        visCooldown = 0
        lock.unlock()
    }

    /// Manually starts decoding a specific mode immediately without waiting for a VIS header.
    public func forceStart(mode: SSTVMode) {
        lock.lock()
        beginImage(mode: mode)
        lock.unlock()
    }

    /// Feeds 48 kHz mono audio samples.
    public func feed(mono: [Float]) {
        guard !mono.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        let tones = extractToneFrequencies(mono)
        for f in tones {
            visBuffer.append(f)
            if visBuffer.count > visWindow {
                visBuffer.removeFirst(visBuffer.count - visWindow)
            }
            if visCooldown > 0 {
                visCooldown -= 1
            } else {
                samplesSinceVISCheck += 1
                if samplesSinceVISCheck >= 120, visBuffer.count >= 11_000 { // check every 10 ms
                    samplesSinceVISCheck = 0
                    if let detected = detectVIS() {
                        visCooldown = Int(Self.toneRate * 1.5)
                        beginImage(mode: detected)
                        continue
                    }
                }
            }

            guard let mode = activeMode else { continue }
            frameBuffer.append(f)
            let needed = Int((mode.frameDuration * Self.toneRate).rounded()) + 120 // slight margin for sync search
            if frameBuffer.count >= needed {
                decodeNextFrame(mode: mode)
            }
        }
    }

    // MARK: - Analytic FM tone discriminator

    private func extractToneFrequencies(_ mono: [Float]) -> [Float] {
        let n = mono.count
        var mixRe = [Float](repeating: 0, count: n)
        var mixIm = [Float](repeating: 0, count: n)
        let step = -2 * Double.pi * 1_750.0 / Self.inputRate
        var p = mixPhase
        for i in 0..<n {
            let x = mono[i]
            mixRe[i] = x * Float(cos(p))
            mixIm[i] = x * Float(sin(p))
            p += step
            if p < -Double.pi { p += 2 * Double.pi }
        }
        mixPhase = p

        var bbRe: [Float] = []
        var bbIm: [Float] = []
        decimator.process(re: mixRe, im: mixIm, outRe: &bbRe, outIm: &bbIm)
        guard !bbRe.isEmpty else { return [] }

        let scale = Float(Self.toneRate / (2 * Double.pi))
        var out = [Float](repeating: 0, count: bbRe.count)
        for i in 0..<bbRe.count {
            let r = bbRe[i], q = bbIm[i]
            let dot = r * prevRe + q * prevIm
            let cross = q * prevRe - r * prevIm
            prevRe = r
            prevIm = q
            var hz = 1_750 + atan2f(cross, dot) * scale
            hz = min(max(hz, 950), 2_500)

            smoothSum -= smoothBox[smoothIdx]
            smoothBox[smoothIdx] = hz
            smoothSum += hz
            smoothIdx = (smoothIdx + 1) % smoothBox.count
            out[i] = smoothSum / Float(smoothBox.count)
        }
        return out
    }

    // MARK: - VIS Header Detection

    /// Checks whether a valid 910 ms VIS header ends right at the tail of `visBuffer`.
    private func detectVIS() -> SSTVMode? {
        let r = Self.toneRate // 12,000 Hz -> 1 ms = 12 samples, 30 ms = 360 samples
        let total = Int(0.910 * r) // 10,920 samples
        guard visBuffer.count >= total else { return nil }
        let start = visBuffer.count - total

        func meanHz(_ ms0: Double, _ ms1: Double) -> Float {
            let a = start + Int(ms0 * 12)
            let b = min(visBuffer.count, start + Int(ms1 * 12))
            guard b > a else { return 0 }
            var s: Float = 0
            for i in a..<b { s += visBuffer[i] }
            return s / Float(b - a)
        }

        // Leader 1 (1900 Hz), 10 ms break (1200 Hz), Leader 2 (1900 Hz), Start bit (1200 Hz), Stop bit (1200 Hz)
        let leader1 = meanHz(60, 260)
        let brk = meanHz(302, 308)
        let leader2 = meanHz(350, 580)
        let startBit = meanHz(616, 634)
        let stopBit = meanHz(886, 904)

        guard abs(leader1 - 1_900) < 85,
              brk < 1_450,
              abs(leader2 - 1_900) < 75,
              abs(startBit - 1_200) < 85,
              abs(stopBit - 1_200) < 85 else {
            return nil
        }

        var code: UInt8 = 0
        var ones = 0
        for bit in 0..<8 {
            let bitStart = 640.0 + Double(bit) * 30.0
            let f = meanHz(bitStart + 6, bitStart + 24)
            guard abs(f - 1_200) > 30 else { return nil } // ambiguous bit
            let isOne = f < 1_200 // SSTV VIS: 1100 Hz = 1, 1300 Hz = 0
            if bit < 7 {
                if isOne { code |= (1 << bit); ones += 1 }
            } else {
                let parityBit = isOne ? 1 : 0
                guard (ones + parityBit) % 2 == 0 else { return nil }
            }
        }
        return SSTVMode.from(visCode: code)
    }

    private func beginImage(mode: SSTVMode) {
        activeMode = mode
        currentFrameIndex = 0
        frameBuffer.removeAll(keepingCapacity: true)
        pendingRobotY = [Float](repeating: 0, count: mode.width)
        rgba = [UInt8](repeating: 18, count: mode.width * mode.height * 4)
        for i in stride(from: 3, to: rgba.count, by: 4) { rgba[i] = 255 }
        let initial = SSTVFrame(mode: mode, width: mode.width, height: mode.height, completedLines: 0, isComplete: false, rgba: rgba)
        let headerCb = onHeaderDetected
        let progressCb = onProgress
        headerCb?(mode)
        progressCb?(initial)
    }

    // MARK: - Frame & Pixel Decoding

    private func decodeNextFrame(mode: SSTVMode) {
        let r = Self.toneRate
        let nominalSamples = Int((mode.frameDuration * r).rounded())

        // Fine-align to the 1200 Hz sync pulse near sample 0 (±5 ms window after frame 0)
        let syncLen = syncDuration(for: mode)
        let syncSamples = max(12, Int(syncLen * r))
        let searchRange = currentFrameIndex == 0 ? 96 : 60
        var bestStart = 0
        if frameBuffer.count > searchRange + syncSamples {
            var bestScore: Float = .greatestFiniteMagnitude
            for offset in 0...searchRange {
                var sum: Float = 0
                for k in 0..<syncSamples { sum += abs(frameBuffer[offset + k] - 1_200) }
                if sum < bestScore {
                    bestScore = sum
                    bestStart = offset
                }
            }
            // Only shift if sync pulse looks genuine (< 150 Hz mean error); otherwise keep free-running clock!
            if bestScore / Float(syncSamples) > 150 {
                bestStart = 0
            }
        }

        let start = bestStart
        let w = mode.width

        func sampleScan(offsetSec: Double, durationSec: Double, count: Int) -> [Float] {
            var out = [Float](repeating: 0, count: count)
            let s0 = Double(start) + offsetSec * r
            let span = durationSec * r
            let step = span / Double(count)
            let n = frameBuffer.count
            for x in 0..<count {
                let idx = min(max(Int((s0 + (Double(x) + 0.5) * step).rounded()), 0), n - 1)
                // 1500 Hz = 0.0 (black), 2300 Hz = 255.0 (white)
                out[x] = min(max((frameBuffer[idx] - 1_500) * (255.0 / 800.0), 0), 255)
            }
            return out
        }

        switch mode {
        case .pd120, .pd180:
            let comp = mode == .pd120 ? 0.121600 : 0.183040
            let t0 = 0.020 + 0.00208
            let y0 = sampleScan(offsetSec: t0, durationSec: comp, count: w)
            let v  = sampleScan(offsetSec: t0 + comp, durationSec: comp, count: w)     // R−Y
            let u  = sampleScan(offsetSec: t0 + 2 * comp, durationSec: comp, count: w) // B−Y
            let y1 = sampleScan(offsetSec: t0 + 3 * comp, durationSec: comp, count: w)
            let row0 = currentFrameIndex * 2
            writeYUVRow(row: row0, width: w, y: y0, u: u, v: v)
            if row0 + 1 < mode.height {
                writeYUVRow(row: row0 + 1, width: w, y: y1, u: u, v: v)
            }

        case .martinM1, .martinM2:
            let comp = mode == .martinM1 ? 0.146432 : 0.073216
            let sep = 0.000572
            let tG = 0.004862 + sep
            let tB = tG + comp + sep
            let tR = tB + comp + sep
            let g = sampleScan(offsetSec: tG, durationSec: comp, count: w)
            let b = sampleScan(offsetSec: tB, durationSec: comp, count: w)
            let red = sampleScan(offsetSec: tR, durationSec: comp, count: w)
            writeRGBRow(row: currentFrameIndex, width: w, r: red, g: g, b: b)

        case .robot36:
            // 9ms sync + 3ms porch + 88ms Y + 4.5ms sep + 1.5ms porch + 44ms chroma (inset 2ms before next sync)
            let y = sampleScan(offsetSec: 0.012, durationSec: 0.0865, count: w)
            let c = sampleScan(offsetSec: 0.106, durationSec: 0.0415, count: w)
            if currentFrameIndex % 2 == 0 {
                pendingRobotY = y
                // Provisional grayscale until odd line brings U; V is c
                let neutral = [Float](repeating: 128, count: w)
                writeYUVRow(row: currentFrameIndex, width: w, y: y, u: neutral, v: c)
                // Save V in temp by storing in odd buffer? Simpler: re-update both rows on odd line using stored V!
                robotLastV = c
            } else {
                let v = robotLastV.count == w ? robotLastV : [Float](repeating: 128, count: w)
                writeYUVRow(row: currentFrameIndex - 1, width: w, y: pendingRobotY, u: c, v: v)
                writeYUVRow(row: currentFrameIndex, width: w, y: y, u: c, v: v)
            }
        }

        let consumed = min(frameBuffer.count, start + nominalSamples)
        frameBuffer.removeFirst(consumed)
        currentFrameIndex += 1

        let completedLines = min(mode.height, currentFrameIndex * mode.linesPerFrame)
        let done = currentFrameIndex >= mode.totalFrames
        let snapshot = SSTVFrame(
            mode: mode, width: mode.width, height: mode.height,
            completedLines: completedLines, isComplete: done, rgba: rgba
        )
        if done { activeMode = nil }
        onProgress?(snapshot)
    }

    private var robotLastV: [Float] = []

    private func syncDuration(for mode: SSTVMode) -> Double {
        switch mode {
        case .pd120, .pd180: return 0.020
        case .martinM1, .martinM2: return 0.004862
        case .robot36: return 0.009
        }
    }

    private func writeRGBRow(row: Int, width: Int, r: [Float], g: [Float], b: [Float]) {
        let base = row * width * 4
        guard base + width * 4 <= rgba.count else { return }
        for x in 0..<width {
            let o = base + x * 4
            rgba[o] = UInt8(r[x].rounded())
            rgba[o + 1] = UInt8(g[x].rounded())
            rgba[o + 2] = UInt8(b[x].rounded())
            rgba[o + 3] = 255
        }
    }

    private func writeYUVRow(row: Int, width: Int, y: [Float], u: [Float], v: [Float]) {
        let base = row * width * 4
        guard base + width * 4 <= rgba.count else { return }
        for x in 0..<width {
            let yy = y[x]
            let uu = u[x] - 128
            let vv = v[x] - 128
            let r = min(max(yy + 1.402 * vv, 0), 255)
            let g = min(max(yy - 0.34414 * uu - 0.71414 * vv, 0), 255)
            let b = min(max(yy + 1.772 * uu, 0), 255)
            let o = base + x * 4
            rgba[o] = UInt8(r.rounded())
            rgba[o + 1] = UInt8(g.rounded())
            rgba[o + 2] = UInt8(b.rounded())
            rgba[o + 3] = 255
        }
    }
}

// MARK: - SSTV Test Signal Synthesizer (for built-in demo & automated self-tests)

public enum SSTVTestSignal {
    /// Synthesizes a complete 48 kHz SSTV audio waveform (VIS header + space horizon & colour bars test image).
    /// - Parameter maxLines: optional cap for fast unit tests; `nil` encodes the full image.
    public static func synthesize(mode: SSTVMode, sampleRate: Double = 48_000, maxFrames: Int? = nil) -> [Float] {
        let w = mode.width
        let h = mode.height
        let rgba = makeSpaceTestCard(width: w, height: h)

        var samples: [Float] = []
        samples.reserveCapacity(Int(sampleRate * (1.2 + Double(maxFrames ?? mode.totalFrames) * mode.frameDuration)))
        var phase = 0.0

        func tone(_ hz: Double, _ seconds: Double) {
            let count = Int((seconds * sampleRate).rounded())
            let step = 2 * Double.pi * hz / sampleRate
            for _ in 0..<count {
                samples.append(Float(0.55 * sin(phase)))
                phase += step
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
            }
        }

        func scanValues(_ values: [Float], duration: Double) {
            let totalSamples = Int((duration * sampleRate).rounded())
            let n = values.count
            for s in 0..<totalSamples {
                let idx = min(n - 1, s * n / max(totalSamples, 1))
                let hz = 1_500.0 + Double(values[idx]) * (800.0 / 255.0)
                let step = 2 * Double.pi * hz / sampleRate
                samples.append(Float(0.55 * sin(phase)))
                phase += step
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
            }
        }

        // 50 ms lead-in silence + standard 910 ms VIS header
        tone(1_500, 0.050)
        tone(1_900, 0.300)
        tone(1_200, 0.010)
        tone(1_900, 0.300)
        tone(1_200, 0.030) // start bit
        let vis = mode.visCode
        var ones = 0
        for bit in 0..<7 {
            let b = (vis >> bit) & 1
            if b == 1 { ones += 1 }
            tone(b == 1 ? 1_100 : 1_300, 0.030)
        }
        tone(ones % 2 == 1 ? 1_100 : 1_300, 0.030) // even parity
        tone(1_200, 0.030) // stop bit

        let frames = min(mode.totalFrames, maxFrames ?? mode.totalFrames)
        for frame in 0..<frames {
            switch mode {
            case .pd120, .pd180:
                let comp = mode == .pd120 ? 0.121600 : 0.183040
                let r0 = frame * 2
                let r1 = min(h - 1, r0 + 1)
                var y0 = [Float](repeating: 0, count: w)
                var y1 = [Float](repeating: 0, count: w)
                var u = [Float](repeating: 0, count: w)
                var v = [Float](repeating: 0, count: w)
                for x in 0..<w {
                    let o0 = (r0 * w + x) * 4
                    let o1 = (r1 * w + x) * 4
                    let (ya, ua, va) = rgbToYUV(rgba[o0], rgba[o0 + 1], rgba[o0 + 2])
                    let (yb, ub, vb) = rgbToYUV(rgba[o1], rgba[o1 + 1], rgba[o1 + 2])
                    y0[x] = ya; y1[x] = yb
                    u[x] = (ua + ub) * 0.5
                    v[x] = (va + vb) * 0.5
                }
                tone(1_200, 0.020)
                tone(1_500, 0.00208)
                scanValues(y0, duration: comp)
                scanValues(v, duration: comp)
                scanValues(u, duration: comp)
                scanValues(y1, duration: comp)

            case .martinM1, .martinM2:
                let comp = mode == .martinM1 ? 0.146432 : 0.073216
                var r = [Float](repeating: 0, count: w)
                var g = [Float](repeating: 0, count: w)
                var b = [Float](repeating: 0, count: w)
                for x in 0..<w {
                    let o = (frame * w + x) * 4
                    r[x] = Float(rgba[o]); g[x] = Float(rgba[o + 1]); b[x] = Float(rgba[o + 2])
                }
                tone(1_200, 0.004862)
                tone(1_500, 0.000572)
                scanValues(g, duration: comp); tone(1_500, 0.000572)
                scanValues(b, duration: comp); tone(1_500, 0.000572)
                scanValues(r, duration: comp); tone(1_500, 0.000572)

            case .robot36:
                var y = [Float](repeating: 0, count: w)
                var c = [Float](repeating: 0, count: w)
                for x in 0..<w {
                    let o = (frame * w + x) * 4
                    let (yv, uv, vv) = rgbToYUV(rgba[o], rgba[o + 1], rgba[o + 2])
                    y[x] = yv
                    c[x] = frame % 2 == 0 ? vv : uv
                }
                tone(1_200, 0.009)
                tone(1_500, 0.003)
                scanValues(y, duration: 0.088)
                tone(frame % 2 == 0 ? 1_500 : 2_300, 0.0045)
                tone(1_900, 0.0015)
                scanValues(c, duration: 0.044)
            }
        }
        return samples
    }

    /// Generates an Earth-from-orbit horizon + SMPTE colour bar test card.
    public static func makeSpaceTestCard(width: Int, height: Int) -> [UInt8] {
        func byte(_ v: Double) -> UInt8 { UInt8(min(255, max(0, v)).rounded()) }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        let bars: [(UInt8, UInt8, UInt8)] = [
            (235, 235, 235), (235, 220, 30), (30, 220, 235), (40, 220, 60),
            (225, 45, 215), (230, 45, 45), (35, 70, 235), (20, 20, 25),
        ]
        for y in 0..<height {
            let v = Double(y) / Double(max(height - 1, 1))
            for x in 0..<width {
                let u = Double(x) / Double(max(width - 1, 1))
                let o = (y * width + x) * 4
                if v < 0.22 {
                    // Top SMPTE colour calibration bars (easy to verify visually & in unit tests!)
                    let idx = min(bars.count - 1, x * bars.count / width)
                    let c = bars[idx]
                    out[o] = c.0; out[o + 1] = c.1; out[o + 2] = c.2
                } else {
                    // Space + glowing blue Earth limb + sunlit golden clouds
                    let dx = u - 0.5
                    let dy = (v - 1.32) * 0.92
                    let dist = sqrt(dx * dx + dy * dy)
                    let earthR = 0.78
                    if dist < earthR {
                        let limb = dist / earthR
                        let swirl = 0.5 + 0.5 * sin(u * 16 + sin(v * 11) * 2.2) * cos(v * 14 - u * 6)
                        let cloud = max(0, swirl - 0.42) * 1.6
                        out[o] = byte(25 + 60 * (1 - limb) + 210 * cloud)
                        out[o + 1] = byte(85 + 95 * (1 - limb) + 165 * cloud)
                        out[o + 2] = byte(195 + 45 * (1 - limb) + 80 * cloud)
                    } else if dist < earthR + 0.045 {
                        // Atmospheric cyan airglow halo
                        let glow = 1 - (dist - earthR) / 0.045
                        out[o] = byte(30 * glow)
                        out[o + 1] = byte(170 * glow + 10)
                        out[o + 2] = byte(240 * glow + 15)
                    } else {
                        // Deep space starfield + golden solar-panel/sun glint in upper right
                        let sunDist = hypot(u - 0.80, v - 0.36)
                        let sun = max(0, 1 - sunDist / 0.14)
                        let starHash = ((x &* 73856093) ^ (y &* 19349663)) & 0x3FF
                        let star: Double = starHash == 1 ? 210 : 0
                        out[o] = byte(8 + 245 * pow(sun, 2) + star)
                        out[o + 1] = byte(10 + 195 * pow(sun, 2.5) + star)
                        out[o + 2] = byte(22 + 110 * pow(sun, 3) + star)
                    }
                }
            }
        }
        return out
    }

    private static func rgbToYUV(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> (Float, Float, Float) {
        let rf = Float(r), gf = Float(g), bf = Float(b)
        let y = 0.299 * rf + 0.587 * gf + 0.114 * bf
        let u = 128 + (-0.168736 * rf - 0.331264 * gf + 0.5 * bf)
        let v = 128 + (0.5 * rf - 0.418688 * gf - 0.081312 * bf)
        return (min(max(y, 0), 255), min(max(u, 0), 255), min(max(v, 0), 255))
    }
}
