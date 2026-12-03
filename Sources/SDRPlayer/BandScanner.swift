import Foundation
import SDRCore

enum ScanState: Equatable {
    case idle
    case seeking(direction: Int)
    case patrolling
    case holding(frequency: Double)

    var isActive: Bool {
        if case .idle = self { return false }
        return true
    }

    var statusText: String? {
        switch self {
        case .idle: return nil
        case .seeking(let d): return d >= 0 ? "正在向后搜台…" : "正在向前搜台…"
        case .patrolling: return "频段巡航扫描中…"
        case .holding(let f): return "扫描命中 \(FrequencyFormat.short(f)) · 守听中"
        }
    }
}

/// Wideband-accelerated station seeker and band patrol scanner.
///
/// Instead of stepping one narrow channel at a time, each hop inspects ~1.8 MHz of FFT spectrum at once,
/// finds local channel maxima above the noise floor (ignoring 28.8 MHz crystal harmonics and DC),
/// and locks onto active signals.
@MainActor
final class BandScanner {
    private weak var radio: RadioController?
    private var task: Task<Void, Never>?

    init(radio: RadioController) {
        self.radio = radio
    }

    func cancel() {
        task?.cancel()
        task = nil
        if let radio {
            radio.scanState = .idle
            radio.setScannerSilent(false)
        }
    }

    /// Seeks to the next (`direction = +1`) or previous (`direction = -1`) active station in the current band.
    func seek(direction: Int) {
        guard let radio else { return }
        cancel()
        if !radio.isRunning {
            radio.start()
            guard radio.isRunning else { return }
        }
        let dir = direction >= 0 ? 1 : -1
        radio.scanState = .seeking(direction: dir)
        radio.scanNotice = nil
        task = Task { [weak self] in
            await self?.runSeek(direction: dir)
        }
    }

    /// Toggles continuous patrol scanning across the current band (pauses on active transmissions, resumes after hold).
    func togglePatrol() {
        guard let radio else { return }
        if case .patrolling = radio.scanState { cancel(); return }
        if case .holding = radio.scanState { cancel(); return }
        cancel()
        if !radio.isRunning {
            radio.start()
            guard radio.isRunning else { return }
        }
        radio.scanState = .patrolling
        radio.scanNotice = nil
        task = Task { [weak self] in
            await self?.runPatrol()
        }
    }

    // MARK: - Seek implementation

    private func runSeek(direction: Int) async {
        guard let radio else { return }
        let startFreq = radio.tunedFrequency
        let (bandLow, bandHigh) = scanBounds(for: radio)
        let step = max(radio.step, 1_000)
        let minSkip = max(step * 1.5, radio.bandwidth * 0.75)

        radio.setScannerSilent(true)
        defer {
            if !Task.isCancelled {
                radio.setScannerSilent(false)
                if case .seeking = radio.scanState { radio.scanState = .idle }
            }
        }

        let hops = buildHops(low: bandLow, high: bandHigh, start: startFreq, direction: direction, sampleRate: radio.sampleRate)
        for (hopIndex, hop) in hops.enumerated() {
            if Task.isCancelled { return }
            guard let frame = await captureHop(center: hop.center, radio: radio) else { continue }
            let candidates = findPeaks(
                in: frame, rangeLow: hop.low, rangeHigh: hop.high,
                step: step, mode: radio.mode, bandwidth: radio.bandwidth,
                thresholdDb: radio.scanSensitivityDb
            )
            let ordered = direction >= 0 ? candidates : candidates.reversed()
            for candidate in ordered {
                if Task.isCancelled { return }
                // On the first hop, only accept stations strictly ahead of startFreq (beyond current station skirt).
                if hopIndex == 0 {
                    if direction >= 0, candidate < startFreq + minSkip { continue }
                    if direction < 0, candidate > startFreq - minSkip { continue }
                } else if abs(candidate - startFreq) < minSkip {
                    continue
                }

                if await lockAndVerify(candidate, radio: radio) {
                    radio.setScannerSilent(false)
                    radio.scanState = .idle
                    radio.scanNotice = String(format: "已锁定 %@（SNR %+.0f dB）", FrequencyFormat.short(candidate), radio.snrDb)
                    return
                }
            }
        }

        // Wrapped all the way around with nothing found — restore starting frequency.
        if !Task.isCancelled {
            radio.tune(to: startFreq, cancelScan: false)
            radio.setScannerSilent(false)
            radio.scanState = .idle
            radio.scanNotice = "当前频段暂未扫到活跃信号"
        }
    }

    // MARK: - Patrol implementation

    private func runPatrol() async {
        guard let radio else { return }
        var cursor = radio.tunedFrequency
        defer {
            if !Task.isCancelled {
                radio.setScannerSilent(false)
                radio.scanState = .idle
            }
        }

        while !Task.isCancelled && radio.isRunning {
            let (bandLow, bandHigh) = scanBounds(for: radio)
            let step = max(radio.step, 1_000)
            let hops = buildHops(low: bandLow, high: bandHigh, start: cursor, direction: 1, sampleRate: radio.sampleRate)

            var hitThisPass = false
            for hop in hops {
                if Task.isCancelled || !radio.isRunning { return }
                radio.scanState = .patrolling
                radio.setScannerSilent(true)

                guard let frame = await captureHop(center: hop.center, radio: radio) else { continue }
                let candidates = findPeaks(
                    in: frame, rangeLow: hop.low, rangeHigh: hop.high,
                    step: step, mode: radio.mode, bandwidth: radio.bandwidth,
                    thresholdDb: radio.scanSensitivityDb
                )

                for candidate in candidates {
                    if Task.isCancelled || !radio.isRunning { return }
                    if await lockAndVerify(candidate, radio: radio) {
                        hitThisPass = true
                        cursor = candidate + max(step, radio.bandwidth * 0.5)
                        if cursor > bandHigh { cursor = bandLow }

                        // Unmute and hold while signal stays active + hang time after carrier drops.
                        radio.setScannerSilent(false)
                        radio.scanState = .holding(frequency: candidate)
                        await holdOnSignal(radio: radio)
                        break
                    }
                }
                if hitThisPass { break }
            }

            if !hitThisPass {
                cursor = bandLow
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
    }

    private func holdOnSignal(radio: RadioController) async {
        var quietElapsed = 0.0
        let pollInterval = 0.15
        while !Task.isCancelled && radio.isRunning {
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1e9))
            let keepThreshold = radio.scanSensitivityDb - 3.5
            if radio.snrDb >= keepThreshold {
                quietElapsed = 0
            } else {
                quietElapsed += pollInterval
                if quietElapsed >= radio.scanHoldSeconds { return }
            }
        }
    }

    // MARK: - Spectrum Hopping & Peak Detection

    private struct Hop {
        let center: Double
        let low: Double
        let high: Double
    }

    private func scanBounds(for radio: RadioController) -> (Double, Double) {
        if let band = radio.currentBand {
            return (max(RtlSdrDevice.minFrequency, band.low), min(RtlSdrDevice.maxFrequency, band.high))
        }
        let low = max(RtlSdrDevice.minFrequency, radio.tunedFrequency - 2_000_000)
        let high = min(RtlSdrDevice.maxFrequency, radio.tunedFrequency + 2_000_000)
        return (low, high)
    }

    private func buildHops(low: Double, high: Double, start: Double, direction: Int, sampleRate: Double) -> [Hop] {
        let span = sampleRate * 0.72 // usable clean span per hop (~1.73 MHz at 2.4 MS/s)
        let minCenter = TuningPlanner.minimumCenter(sampleRate: sampleRate)
        var baseHops: [Hop] = []

        var segLow = low
        while segLow < high - 1 {
            let segHigh = min(high, segLow + span)
            var center = (segLow + segHigh) / 2
            // Shift center slightly if the entire segment is tiny so the band doesn't sit right on DC.
            if segHigh - segLow < sampleRate * 0.35 {
                center = segHigh + sampleRate * 0.15
            }
            center = min(max(center, minCenter), RtlSdrDevice.maxFrequency)
            baseHops.append(Hop(center: center, low: segLow, high: segHigh))
            segLow = segHigh
        }
        guard !baseHops.isEmpty else { return [] }

        let startIdx = baseHops.firstIndex { start >= $0.low && start <= $0.high } ?? 0
        var ordered: [Hop] = []
        for k in 0..<baseHops.count {
            let idx = (startIdx + (direction >= 0 ? k : -k) + baseHops.count * 2) % baseHops.count
            ordered.append(baseHops[idx])
        }
        // Append startIdx once more at the end so frequencies on the other side of `start` within startIdx are also covered.
        if baseHops.count > 1 {
            ordered.append(baseHops[startIdx])
        }
        return ordered
    }

    private func captureHop(center: Double, radio: RadioController) async -> SpectrumStore.Frame? {
        let previousId = radio.engine.spectrumStore.latestFrame()?.id ?? 0
        if abs(radio.centerFrequency - center) > 500 {
            radio.setHardwareCenterForScan(center)
            // Allow PLL + USB ring buffers to flush old frequency samples.
            try? await Task.sleep(nanoseconds: 140_000_000)
        }
        let afterFlushId = radio.engine.spectrumStore.latestFrame()?.id ?? previousId
        let deadline = Date().addingTimeInterval(0.45)
        while Date() < deadline && !Task.isCancelled {
            if let frame = radio.engine.spectrumStore.latestFrame(),
               frame.id > afterFlushId,
               abs(frame.centerFrequency - center) < 2_000 {
                return frame
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return radio.engine.spectrumStore.latestFrame()
    }

    private func findPeaks(
        in frame: SpectrumStore.Frame,
        rangeLow: Double,
        rangeHigh: Double,
        step: Double,
        mode: DemodMode,
        bandwidth: Double,
        thresholdDb: Double
    ) -> [Double] {
        let n = frame.db.count
        guard n >= 64 else { return [] }
        let fs = frame.sampleRate
        let fullLow = frame.centerFrequency - fs / 2
        let binHz = fs / Double(n)

        // Estimate per-bin noise floor from 20th percentile of middle 80%.
        let lo = n / 10, hi = n - lo, dc = n / 2
        var slice: [Float] = []
        slice.reserveCapacity(hi - lo)
        for i in lo..<hi where abs(i - dc) > 3 { slice.append(frame.db[i]) }
        guard !slice.isEmpty else { return [] }
        slice.sort()
        let noiseFloorBin = Double(slice[slice.count / 5]) + 0.9

        let firstCh = (rangeLow / step).rounded(.up) * step
        var channels: [Double] = []
        var scores: [Double] = []

        let pb = mode.passband(bandwidth: bandwidth)
        var f = firstCh
        while f <= rangeHigh + 0.5 {
            defer { f += step }
            // Skip frequencies too close to hardware DC or outside usable ±44% of sample rate.
            if abs(f - frame.centerFrequency) < 14_000 { continue }
            if abs(f - frame.centerFrequency) > fs * 0.44 { continue }
            if Self.isCrystalSpur(f, bandwidth: bandwidth) { continue }

            let b0 = max(0, Int(((f + pb.low) - fullLow) / binHz))
            let b1 = min(n - 1, Int(((f + pb.high) - fullLow) / binHz))
            guard b1 >= b0 else { continue }

            // Compute linear mean power across passband bins AND peak bin, to reject single-bin clock spurs on wide modes.
            var linSum = 0.0
            var peakDb = -200.0
            var activeBins = 0
            for b in b0...b1 {
                let v = Double(frame.db[b])
                linSum += pow(10, v / 10)
                if v > peakDb { peakDb = v }
                if v > noiseFloorBin + 5 { activeBins += 1 }
            }
            let count = Double(b1 - b0 + 1)
            let meanDb = 10 * log10(linSum / count + 1e-20)

            let snr: Double
            if mode == .wfm {
                // Real WFM broadcast occupies tens of kHz, not 1 narrow spur bin.
                guard activeBins >= max(4, Int(count * 0.12)) else { continue }
                snr = meanDb - noiseFloorBin
            } else {
                snr = max(meanDb - noiseFloorBin, (peakDb - noiseFloorBin) - 3.5)
            }
            channels.append(f)
            scores.append(snr)
        }

        guard !channels.isEmpty else { return [] }

        // Keep local maxima >= thresholdDb so wide stations land dead-centre instead of on their skirts.
        var peaks: [Double] = []
        for i in channels.indices where scores[i] >= thresholdDb {
            let leftOK = i == 0 || scores[i] >= scores[i - 1] - 0.3
            let rightOK = i == channels.count - 1 || scores[i] > scores[i + 1] - 0.3
            if leftOK && rightOK {
                if let last = peaks.last, abs(channels[i] - last) < max(step * 1.5, bandwidth * 0.6) {
                    continue
                }
                peaks.append(channels[i])
            }
        }
        return peaks
    }

    private func lockAndVerify(_ candidate: Double, radio: RadioController) async -> Bool {
        radio.tune(to: candidate, cancelScan: false)
        try? await Task.sleep(nanoseconds: 220_000_000)
        if Task.isCancelled { return false }
        return radio.snrDb >= max(4.5, radio.scanSensitivityDb - 3.0)
    }

    /// Rejects internal multiples of 14.4 MHz / 28.8 MHz crystal harmonics (e.g. 14.4, 144.0, 259.2, 432.0, 1555.2 MHz).
    private static func isCrystalSpur(_ hz: Double, bandwidth: Double) -> Bool {
        let base = 14_400_000.0
        let nearest = (hz / base).rounded() * base
        guard nearest > 0 else { return false }
        return abs(hz - nearest) < max(12_000, min(bandwidth * 0.25, 35_000))
    }
}
