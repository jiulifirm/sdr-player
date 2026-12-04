import AppKit
import Foundation
import Observation
import SDRCore

/// Thread-safe squelch-gated WAV recorder used during automated satellite passes so only actual
/// signal-bearing audio segments (plus a smooth hang tail) are saved to disk without minutes of static.
final class GatedPassAudioBox: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: WAVWriter?
    private var gateOpen = false
    private(set) var writtenFrames: Int = 0

    var recordedSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return Double(writtenFrames) / 48_000.0
    }

    func open(url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        writer?.close()
        writer = try WAVWriter(url: url, sampleRate: 48_000, channels: 2)
        writtenFrames = 0
        gateOpen = false
    }

    func setGateOpen(_ open: Bool) {
        lock.lock()
        gateOpen = open
        lock.unlock()
    }

    func feed(interleavedStereo samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        guard gateOpen, let w = writer else { return }
        w.write(interleaved: samples)
        writtenFrames += samples.count / 2
    }

    func close() -> Double {
        lock.lock()
        defer { lock.unlock() }
        let secs = Double(writtenFrames) / 48_000.0
        writer?.close()
        writer = nil
        gateOpen = false
        writtenFrames = 0
        return secs
    }
}

/// Summary record for a completed or active satellite pass monitored by `PassWatchdog`.
struct WatchedPassRecord: Identifiable, Codable {
    let id: String
    let satelliteName: String
    let noradID: Int
    let kindBadge: String
    let startTime: Date
    let maxTime: Date
    let endTime: Date
    let predictedMaxElDeg: Double
    var observedMaxElDeg: Double
    var maxSnrDb: Double
    var maxWidebandRiseDb: Double
    var peakFrequencyMHz: Double
    var activeSignalSeconds: Int
    var savedAudioSeconds: Double
    var savedFiles: [String]
    var note: String
    var state: String // "进行中" | "已捕获媒体" | "未检出有效信号"
}

/// Autonomous sequential satellite pass scheduler & media capture controller:
/// - Prevents macOS idle system/USB sleep while keeping display sleep normal
/// - Tracks Wuhu's (or current groundStation's) upcoming passes in chronological order (resolving overlaps by elevation)
/// - Automatically tunes with 1 Hz SGP4 Doppler, scans RS-44's 60 kHz transponder & ISS's dual VHF/UHF frequencies
/// - Saves signal-gated WAV audio, decoded SSTV PNG images, and active Meteor-M LRPT `.cu8` baseband + spectrograms
@Observable
@MainActor
final class PassWatchdog {
    @ObservationIgnored private unowned let radio: RadioController
    @ObservationIgnored let audioBox = GatedPassAudioBox()

    private(set) var isActive = false
    private(set) var statusBanner: String = ""
    private(set) var records: [WatchedPassRecord] = []

    private var timer: Timer?
    private var sleepAssertion: NSObjectProtocol?
    private var endDeadline: Date?
    private var externalReportURL: URL?

    // Active pass state
    private var activePass: SatellitePass?
    private var activeRecord: WatchedPassRecord?
    private var stagingAudioURL: URL?
    private var activeIQURL: URL?
    private var iqStartedAt: Date?
    private var savedSSTVForPass = false
    private var savedPeakShotForPass = false
    private var hangCountdownTicks = 0
    private var secondsIntoPass = 0
    private var lastReportWrite: Date = .distantPast
    private var lastTLERefresh: Date = Date()

    static let mediaFolder: URL = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sdr-player/saved_satellite_media", isDirectory: true)

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static let shortFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let fileFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmm"
        return f
    }()

    init(radio: RadioController) {
        self.radio = radio
    }

    func start(hours: Double = 15.0, reportURL: URL? = nil, muteSpeaker: Bool = false) {
        guard !isActive else { return }
        isActive = true
        endDeadline = Date().addingTimeInterval(hours * 3_600)
        if let reportURL { self.externalReportURL = reportURL }

        try? FileManager.default.createDirectory(at: Self.mediaFolder, withIntermediateDirectories: true)

        // Keep USB & CPU awake overnight without preventing display sleep
        sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: "SDR Player 卫星过境自动蹲守与信号录制"
        )

        if muteSpeaker {
            radio.muted = true
        }
        radio.autoGain = false
        radio.gainTenthsDb = 421 // 42.1 dB high LNA sensitivity for weak LEO VHF/UHF downlinks
        radio.sampleRate = 1_440_000
        radio.workspaceLayout = .splitEarth
        radio.earthEngineMode = .worldWind
        radio.showInspector = true
        radio.inspectorTab = .satellite

        if !radio.isRunning {
            radio.start()
        }
        radio.recomputePasses()

        statusBanner = "🛰 自动过境蹲守已启动（观测地：\(radio.groundStation.name)）"
        writeMarkdownReport()

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        guard isActive else { return }
        if activePass != nil {
            finalizeActivePass(now: Date(), reason: "手动结束蹲守")
        }
        timer?.invalidate()
        timer = nil
        if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
        isActive = false
        radio.dopplerTracking = false
        statusBanner = ""
        writeMarkdownReport()
    }

    private static func passKey(_ pass: SatellitePass) -> String {
        // Stable bucket keyed by NORAD ID + 15-minute TCA window so 1s AOS refinement jitter never splits a pass
        let tcaBucket = Int((pass.maxTime.timeIntervalSince1970 / 900.0).rounded())
        return "\(pass.satellite.noradID)-\(tcaBucket)"
    }

    // MARK: - 1 Hz Mission Control Tick

    private func tick() {
        let now = Date()
        if let deadline = endDeadline, now >= deadline {
            if activePass != nil {
                finalizeActivePass(now: now, reason: "计划值守时段结束")
            }
            statusBanner = "✅ 计划过境蹲守已完成（共记录 \(records.count) 次过境）"
            writeMarkdownReport()
            stop()
            return
        }

        // Refresh live CelesTrak TLEs every 3 hours when idle
        if activePass == nil && now.timeIntervalSince(lastTLERefresh) > 3 * 3_600 {
            lastTLERefresh = now
            radio.refreshTLEs()
        }

        if !radio.isRunning {
            radio.start()
        }

        // Candidate passes >= 12° peak over station
        let schedule = SatellitePropagator.predictPasses(
            for: radio.satellites,
            station: radio.groundStation,
            from: now.addingTimeInterval(-1_500),
            hours: 16,
            minElevationDeg: 12
        )

        // Pick best currently overhead pass (elevation >= 1.5°)
        let activeKey = activePass.map(Self.passKey)
        let liveCandidates: [(SatellitePass, SatelliteObservation, Double)] = schedule.compactMap { pass in
            guard now >= pass.startTime.addingTimeInterval(-10),
                  now <= pass.endTime.addingTimeInterval(10),
                  let obs = SatellitePropagator.observe(pass.satellite, from: radio.groundStation, at: now),
                  obs.elevationDeg >= 1.5 else { return nil }
            var score = pass.maxElevationDeg + max(0, obs.elevationDeg) * 0.45
            if activeKey == Self.passKey(pass) && obs.elevationDeg >= 7.0 {
                score += 10.0 // hysteresis to prevent mid-pass thrashing
            }
            return (pass, obs, score)
        }

        if let best = liveCandidates.max(by: { $0.2 < $1.2 }) {
            let chosenPass = best.0
            let obs = best.1
            if activeKey != Self.passKey(chosenPass) {
                if activePass != nil {
                    finalizeActivePass(now: now, reason: "切换至更高仰角过境卫星 \(chosenPass.satellite.name)")
                }
                beginPass(chosenPass, obs: obs, now: now)
            }
            stepActivePass(chosenPass, obs: obs, now: now)
        } else {
            if activePass != nil {
                finalizeActivePass(now: now, reason: "卫星出境")
            }
            // Standby mode: show countdown to next pass
            if let next = schedule.first(where: { $0.endTime > now }) {
                let waitSec = max(0, Int(next.startTime.timeIntervalSince(now)))
                let mins = waitSec / 60
                let secs = waitSec % 60
                statusBanner = String(
                    format: "🛰 蹲守待机（%@）· 下一颗：%@（%@ 入境，最高 %.0f°，倒计时 %dm %02ds）",
                    radio.groundStation.name,
                    next.satellite.name,
                    Self.shortFmt.string(from: next.startTime),
                    next.maxElevationDeg,
                    mins, secs
                )
                if radio.selectedSatelliteID != next.satellite.noradID {
                    radio.selectedSatelliteID = next.satellite.noradID
                }
            } else {
                statusBanner = "🛰 蹲守待机中（暂无近期 ≥12° 过境）"
            }
            if now.timeIntervalSince(lastReportWrite) > 120 {
                writeMarkdownReport(upcoming: schedule)
            }
        }
    }

    // MARK: - Active Pass Lifecycle

    private func beginPass(_ pass: SatellitePass, obs: SatelliteObservation, now: Date) {
        activePass = pass
        secondsIntoPass = 0
        savedSSTVForPass = false
        savedPeakShotForPass = false
        hangCountdownTicks = 0
        activeIQURL = nil
        iqStartedAt = nil

        let sat = pass.satellite
        radio.selectedSatelliteID = sat.noradID
        radio.focusGlobeOnSatellite()

        // Configure optimal receiver mode & bandwidth for this spacecraft
        if sat.noradID == 57166 || sat.noradID == 59051 {
            // Meteor-M N2-3 / N2-4 LRPT 137.900 MHz
            if radio.sampleRate != 960_000 { radio.sampleRate = 960_000 }
            radio.mode = .wfm
            radio.bandwidth = 140_000
            radio.squelchMode = .off
            radio.dopplerTracking = false
            radio.tune(to: 137_900_000)
        } else {
            if radio.sampleRate != 1_440_000 { radio.sampleRate = 1_440_000 }
            radio.squelchMode = .off // gated WAV handles clean audio extraction without clipping weak DX
            if sat.noradID == 25544 {
                // ISS: probe 145.800 MHz SSTV/APRS first for 20s, then monitor 437.800 MHz FM voice repeater
                radio.clearSSTV()
                radio.mode = .nfm
                radio.bandwidth = 16_000
                radio.dopplerTracking = false
                radio.tune(to: obs.dopplerFrequency(nominalHz: 145_800_000))
            } else if sat.noradID == 44909 {
                // RS-44 linear transponder + CW beacon
                radio.mode = .usb
                radio.bandwidth = 2_800
                radio.dopplerTracking = false
                radio.tune(to: obs.dopplerFrequency(nominalHz: 435_605_000) - 700)
            } else {
                radio.mode = sat.mode
                radio.bandwidth = sat.bandwidth
                radio.dopplerTracking = true
                radio.selectAndTuneSatellite(sat)
                radio.squelchMode = .off
            }
        }

        // Open staging WAV for voice / SSTV / telemetry satellites
        let safeName = Self.slug(sat.name)
        let stamp = Self.fileFmt.string(from: pass.startTime)
        if sat.kind != .digitalImage {
            let stageURL = Self.mediaFolder.appendingPathComponent(".staging_\(stamp)_\(safeName).wav")
            try? audioBox.open(url: stageURL)
            stagingAudioURL = stageURL
        } else {
            stagingAudioURL = nil
        }

        activeRecord = WatchedPassRecord(
            id: pass.id,
            satelliteName: sat.name,
            noradID: sat.noradID,
            kindBadge: sat.kind.badge,
            startTime: pass.startTime,
            maxTime: pass.maxTime,
            endTime: pass.endTime,
            predictedMaxElDeg: pass.maxElevationDeg,
            observedMaxElDeg: obs.elevationDeg,
            maxSnrDb: 0,
            maxWidebandRiseDb: 0,
            peakFrequencyMHz: radio.tunedFrequency / 1e6,
            activeSignalSeconds: 0,
            savedAudioSeconds: 0,
            savedFiles: [],
            note: "正在跟踪接收…",
            state: "进行中"
        )
        writeMarkdownReport()
    }

    private func stepActivePass(_ pass: SatellitePass, obs: SatelliteObservation, now: Date) {
        guard var rec = activeRecord else { return }
        secondsIntoPass += 1
        rec.observedMaxElDeg = max(rec.observedMaxElDeg, obs.elevationDeg)

        let sat = pass.satellite
        let metrics = analyzeSpectrumAndRetune(sat: sat, obs: obs)

        if metrics.peakSnrDb > rec.maxSnrDb {
            rec.maxSnrDb = metrics.peakSnrDb
            rec.peakFrequencyMHz = metrics.peakFreqHz / 1e6
        }
        rec.maxWidebandRiseDb = max(rec.maxWidebandRiseDb, metrics.widebandRiseDb)

        let signalPresent: Bool
        if sat.kind == .digitalImage {
            signalPresent = metrics.widebandRiseDb >= 1.8 || metrics.peakSnrDb >= 8.5
        } else {
            signalPresent = metrics.peakSnrDb >= 7.5
        }

        if signalPresent {
            rec.activeSignalSeconds += 1
            hangCountdownTicks = 2 // 2-second hang tail after voice/CW syllable
        } else if hangCountdownTicks > 0 {
            hangCountdownTicks -= 1
        }

        // Gate audio WAV recording
        audioBox.setGateOpen(signalPresent || hangCountdownTicks > 0)
        rec.savedAudioSeconds = audioBox.recordedSeconds

        // Check SSTV image progress (ISS / amateur SSTV)
        if !savedSSTVForPass, let frame = radio.sstvFrame, frame.completedLines >= 24,
           (frame.isComplete || obs.elevationDeg < 4.0) {
            if let pngURL = saveSSTVToMediaFolder(sat: sat, pass: pass) {
                rec.savedFiles.append(pngURL.lastPathComponent)
                savedSSTVForPass = true
            }
        }

        // Meteor-M LRPT baseband IQ capture when real QPSK signal is present (or near high-elevation TCA if rising)
        if sat.kind == .digitalImage {
            if activeIQURL == nil && signalPresent && obs.elevationDeg >= 10.0 {
                let stamp = Self.fileFmt.string(from: pass.startTime)
                let iqURL = Self.mediaFolder.appendingPathComponent(
                    "\(stamp)_\(Self.slug(sat.name))_LRPT_\(Int(radio.sampleRate / 1000))ksps_137900kHz.cu8"
                )
                if (try? radio.engine.startIQRecording(to: iqURL)) != nil {
                    activeIQURL = iqURL
                    iqStartedAt = now
                }
            } else if let started = iqStartedAt, now.timeIntervalSince(started) >= 240 {
                // Cap single pass raw IQ at 4 minutes (~460 MB at 960 kS/s) around strongest elevation
                radio.engine.stopIQRecording()
                iqStartedAt = nil
            }
        }

        // Capture peak globe + waterfall screenshot when near max elevation & signal seen (or at peak for >=35° passes)
        let nearPeak = abs(now.timeIntervalSince(pass.maxTime)) <= 12
        if !savedPeakShotForPass && ((signalPresent && obs.elevationDeg >= 15) || (nearPeak && pass.maxElevationDeg >= 35)) {
            let stamp = Self.fileFmt.string(from: pass.startTime)
            let shotURL = Self.mediaFolder.appendingPathComponent("\(stamp)_\(Self.slug(sat.name))_peak_waterfall.png")
            WindowSnapshot.save(to: shotURL)
            if FileManager.default.fileExists(atPath: shotURL.path) {
                rec.savedFiles.append(shotURL.lastPathComponent)
                savedPeakShotForPass = true
            }
        }

        activeRecord = rec
        statusBanner = String(
            format: "🔴 正在蹲守：%@ · 仰角 %.1f°(%@) · 峰值 SNR %+.1f dB · 有效信号 %ds",
            sat.name, obs.elevationDeg, obs.compassDirection, rec.maxSnrDb, rec.activeSignalSeconds
        )

        if now.timeIntervalSince(lastReportWrite) >= 15 {
            writeMarkdownReport()
        }
    }

    private func finalizeActivePass(now: Date, reason: String) {
        guard let pass = activePass, var rec = activeRecord else { return }
        let sat = pass.satellite

        // Stop any active IQ capture
        if activeIQURL != nil {
            radio.engine.stopIQRecording()
            if let iqURL = activeIQURL {
                let sz = (try? FileManager.default.attributesOfItem(atPath: iqURL.path)[.size] as? Int) ?? 0
                if rec.activeSignalSeconds >= 3 && sz > 1_000_000 {
                    rec.savedFiles.append("\(iqURL.lastPathComponent) (\(sz / 1_048_576) MB)")
                } else {
                    try? FileManager.default.removeItem(at: iqURL)
                }
            }
            activeIQURL = nil
            iqStartedAt = nil
        }

        // Save partial SSTV image if at least 16 lines were decoded before LOS
        if !savedSSTVForPass, let frame = radio.sstvFrame, frame.completedLines >= 16 {
            if let pngURL = saveSSTVToMediaFolder(sat: sat, pass: pass) {
                rec.savedFiles.append(pngURL.lastPathComponent)
                savedSSTVForPass = true
            }
        }

        // Finalize gated WAV audio
        let audioSecs = audioBox.close()
        rec.savedAudioSeconds = audioSecs
        if let stageURL = stagingAudioURL {
            if audioSecs >= 1.5 && rec.activeSignalSeconds >= 2 {
                let stamp = Self.fileFmt.string(from: pass.startTime)
                let finalURL = Self.mediaFolder.appendingPathComponent(
                    String(format: "%@_%@_audio_%.0fs.wav", stamp, Self.slug(sat.name), audioSecs)
                )
                try? FileManager.default.removeItem(at: finalURL)
                try? FileManager.default.moveItem(at: stageURL, to: finalURL)
                rec.savedFiles.insert(finalURL.lastPathComponent, at: 0)
            } else {
                try? FileManager.default.removeItem(at: stageURL)
            }
            stagingAudioURL = nil
        }

        let capturedMedia = rec.savedFiles.contains { $0.hasSuffix(".wav") || $0.contains(".cu8") || $0.contains("SSTV") }
        if capturedMedia {
            rec.state = "已捕获媒体"
            rec.note = String(format: "检出有效信号 %ds（最高 SNR %+.1f dB @ %.4f MHz），已落盘保存", rec.activeSignalSeconds, rec.maxSnrDb, rec.peakFrequencyMHz)
        } else if rec.activeSignalSeconds >= 2 {
            rec.state = "检出微弱载波"
            rec.note = String(format: "短促微弱信号 %ds（最高 SNR %+.1f dB），未达有效音图像保存门限", rec.activeSignalSeconds, rec.maxSnrDb)
        } else {
            rec.state = "未检出有效信号"
            rec.note = String(format: "过境期间最高仰角 %.1f°，底噪上方峰值 %.1f dB（卫星未开机/地影休眠或低仰角遮挡）", rec.observedMaxElDeg, rec.maxSnrDb)
        }

        records.append(rec)
        activePass = nil
        activeRecord = nil
        radio.dopplerTracking = false
        writeMarkdownReport()
    }

    // MARK: - Live Spectrum Signal Analyzer & Smart Transponder Retuning

    private func analyzeSpectrumAndRetune(sat: SatelliteElement, obs: SatelliteObservation) -> (peakSnrDb: Double, peakFreqHz: Double, widebandRiseDb: Double) {
        guard let frame = radio.engine.spectrumStore.latestFrame(), frame.db.count >= 256 else {
            return (max(0, radio.snrDb), radio.tunedFrequency, 0)
        }
        let n = frame.db.count
        let fMin = frame.centerFrequency - frame.sampleRate * 0.5
        let binHz = frame.sampleRate / Double(n)

        func binIndex(_ hz: Double) -> Int {
            max(0, min(n - 1, Int(((hz - fMin) / binHz).rounded())))
        }

        // Local noise floor from middle 20%..60% sorted bins (robust against strong local carriers & DC)
        let sorted = frame.db.sorted()
        let floorDb = Double(sorted[n * 45 / 100])

        if sat.noradID == 57166 || sat.noradID == 59051 {
            // Meteor-M 137.900 MHz LRPT (~120 kHz wide QPSK)
            let centerHz = obs.dopplerFrequency(nominalHz: 137_900_000)
            let b0 = binIndex(centerHz - 55_000)
            let b1 = binIndex(centerHz + 55_000)
            var sumSignal = 0.0
            var peakDb = -140.0
            var peakIdx = b0
            if b1 > b0 {
                for i in b0...b1 {
                    let v = Double(frame.db[i])
                    sumSignal += v
                    if v > peakDb { peakDb = v; peakIdx = i }
                }
                sumSignal /= Double(b1 - b0 + 1)
            }
            // Flanking reference noise windows (137.70-137.78 & 138.02-138.10 MHz)
            let l0 = binIndex(137_700_000), l1 = binIndex(137_780_000)
            let r0 = binIndex(138_020_000), r1 = binIndex(138_100_000)
            var refSum = 0.0; var refCnt = 0
            if l1 > l0 { for i in l0...l1 { refSum += Double(frame.db[i]); refCnt += 1 } }
            if r1 > r0 { for i in r0...r1 { refSum += Double(frame.db[i]); refCnt += 1 } }
            let refFloor = refCnt > 0 ? refSum / Double(refCnt) : floorDb
            return (max(0, peakDb - refFloor), fMin + Double(peakIdx) * binHz, max(0, sumSignal - refFloor))
        }

        if sat.noradID == 44909 {
            // RS-44: scan CW beacon (435.605) + linear SSB/CW transponder (435.610 - 435.670 MHz)
            let lowHz = obs.dopplerFrequency(nominalHz: 435_602_000)
            let highHz = obs.dopplerFrequency(nominalHz: 435_674_000)
            let b0 = binIndex(lowHz), b1 = binIndex(highHz)
            var peakDb = -140.0
            var peakIdx = b0
            if b1 > b0 {
                for i in b0...b1 {
                    let v = Double(frame.db[i])
                    if v > peakDb { peakDb = v; peakIdx = i }
                }
            }
            let peakHz = fMin + Double(peakIdx) * binHz
            let snr = max(0, peakDb - floorDb)
            // Auto-lock USB demodulator onto active SSB/CW peak (offset -800 Hz so CW/SSB tone is clearly audible)
            if snr >= 7.5 && abs(radio.tunedFrequency - (peakHz - 800)) > 600 {
                radio.tune(to: peakHz - 800, keepDoppler: true)
            }
            return (snr, peakHz, 0)
        }

        if sat.noradID == 25544 {
            // ISS dual-band smart monitor:
            // First 20s (and briefly for 8s around peak if quiet) check 145.800 SSTV + 145.825 APRS;
            // otherwise monitor 437.800 MHz Cross-Band FM Voice Repeater!
            let sstvActive = (radio.sstvFrame?.completedLines ?? 0) > 2
            let probeVHF = sstvActive || secondsIntoPass <= 20 || (secondsIntoPass >= 240 && secondsIntoPass <= 248 && (activeRecord?.activeSignalSeconds ?? 0) == 0)
            let nominalTarget = probeVHF ? 145_800_000.0 : 437_800_000.0
            let dopplerHz = obs.dopplerFrequency(nominalHz: nominalTarget)
            if abs(radio.tunedFrequency - dopplerHz) > 250 {
                radio.tune(to: dopplerHz, keepDoppler: true)
            }
            let b0 = binIndex(dopplerHz - 7_500), b1 = binIndex(dopplerHz + 7_500)
            var peakDb = -140.0; var peakIdx = b0
            if b1 > b0 {
                for i in b0...b1 {
                    let v = Double(frame.db[i])
                    if v > peakDb { peakDb = v; peakIdx = i }
                }
            }
            // If probing VHF and APRS 145.825 MHz is also inside our 1.44 MHz window, check 145.825 too
            if probeVHF {
                let aprsHz = obs.dopplerFrequency(nominalHz: 145_825_000)
                let a0 = binIndex(aprsHz - 6_000), a1 = binIndex(aprsHz + 6_000)
                if a1 > a0 {
                    for i in a0...a1 {
                        let v = Double(frame.db[i])
                        if v > peakDb { peakDb = v; peakIdx = i }
                    }
                }
            }
            return (max(0, peakDb - floorDb), fMin + Double(peakIdx) * binHz, 0)
        }

        // Standard NFM / FM voice satellites (CSS Tiangong, SO-50, AO-91, PO-101)
        let dopplerHz = obs.dopplerFrequency(nominalHz: sat.downlinkHz)
        if abs(radio.tunedFrequency - dopplerHz) > 200 {
            radio.tune(to: dopplerHz, keepDoppler: true)
        }
        let b0 = binIndex(dopplerHz - 7_500), b1 = binIndex(dopplerHz + 7_500)
        var peakDb = -140.0; var peakIdx = b0
        if b1 > b0 {
            for i in b0...b1 {
                let v = Double(frame.db[i])
                if v > peakDb { peakDb = v; peakIdx = i }
            }
        }
        return (max(0, peakDb - floorDb), fMin + Double(peakIdx) * binHz, 0)
    }

    private func saveSSTVToMediaFolder(sat: SatelliteElement, pass: SatellitePass) -> URL? {
        guard let frame = radio.sstvFrame, let cg = SSTVPanelView.makeCGImage(from: frame) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let stamp = Self.fileFmt.string(from: pass.startTime)
        let modeName = frame.mode.rawValue.replacingOccurrences(of: " ", with: "")
        let url = Self.mediaFolder.appendingPathComponent("\(stamp)_\(Self.slug(sat.name))_SSTV_\(modeName).png")
        try? png.write(to: url)
        return url
    }

    // MARK: - Live Markdown Mission Log

    private func writeMarkdownReport(upcoming: [SatellitePass]? = nil) {
        lastReportWrite = Date()
        let upcomingList = upcoming ?? SatellitePropagator.predictPasses(
            for: radio.satellites, station: radio.groundStation, from: Date(), hours: 15, minElevationDeg: 12
        )

        var lines: [String] = []
        lines.append("# 🛰 芜湖卫星过境自动蹲守与数据接收实录")
        lines.append("")
        lines.append("- **观测站**：\(radio.groundStation.name)（`\(String(format: "%.4f°N, %.4f°E", radio.groundStation.latitude, radio.groundStation.longitude))`）")
        lines.append("- **接收设备**：\(radio.engine.deviceInfo?.displayName ?? "RTL-SDR Blog V4")（射频增益 `\(String(format: "%.1f dB", Double(radio.gainTenthsDb) / 10.0))` · 扬声器已静音防扰眠 · 系统防休眠已开启）")
        lines.append("- **最近刷新**：`\(Self.timeFmt.string(from: Date()))`")
        lines.append("- **当前状态**：\(statusBanner.isEmpty ? "已停止" : statusBanner)")
        lines.append("- **媒体保存目录**：`\(Self.mediaFolder.path)`")
        lines.append("")

        if let cur = activeRecord {
            lines.append("## 🔴 当前正在过境跟踪")
            lines.append("")
            lines.append("- **\(cur.satelliteName)**（NORAD `\(cur.noradID)` · `\(cur.kindBadge)`）")
            lines.append("- **时间窗**：`\(Self.shortFmt.string(from: cur.startTime)) → \(Self.shortFmt.string(from: cur.maxTime))（最高 \(String(format: "%.1f°", cur.predictedMaxElDeg))）→ \(Self.shortFmt.string(from: cur.endTime))`")
            lines.append("- **实时峰值 SNR**：`\(String(format: "%+.1f dB", cur.maxSnrDb))` @ `\(String(format: "%.4f MHz", cur.peakFrequencyMHz))` · 有效信号累计 `\(cur.activeSignalSeconds) 秒` · 已录有效音频 `\(String(format: "%.1f 秒", cur.savedAudioSeconds))`")
            lines.append("")
        }

        lines.append("## 📋 已完成过境接收记录（\(records.count) 次）")
        lines.append("")
        if records.isEmpty {
            lines.append("> 正在等待第一颗卫星过境完成…")
        } else {
            lines.append("| 时间窗 | 卫星 | 实测最高仰角 | 峰值 SNR | 结果状态 | 已保存音频/图像/基带文件 | 备注 |")
            lines.append("| :--- | :--- | :---: | :---: | :---: | :--- | :--- |")
            for r in records {
                let win = "\(Self.shortFmt.string(from: r.startTime))–\(Self.shortFmt.string(from: r.endTime))"
                let files = r.savedFiles.isEmpty ? "—" : r.savedFiles.map { "`\($0)`" }.joined(separator: "<br>")
                lines.append(String(
                    format: "| `%@` | **%@** | `%.1f°` | `%+.1f dB` | %@ | %@ | %@ |",
                    win, r.satelliteName, r.observedMaxElDeg, r.maxSnrDb, r.state, files, r.note
                ))
            }
        }
        lines.append("")

        lines.append("## ⏳ 后续排队待蹲守过境（仰角 ≥ 12°）")
        lines.append("")
        lines.append("| 入境 → 最高 → 出境 | 最高仰角 | 卫星 | 调制与信号类型 |")
        lines.append("| :--- | :---: | :--- | :--- |")
        for p in upcomingList.prefix(16) where p.id != activePass?.id {
            let win = "\(Self.timeFmt.string(from: p.startTime)) → \(Self.shortFmt.string(from: p.maxTime)) → \(Self.shortFmt.string(from: p.endTime))"
            lines.append(String(
                format: "| `%@` | `%.1f°` | **%@** | `%.3f MHz` %@ (%@) |",
                win, p.maxElevationDeg, p.satellite.name, p.satellite.downlinkHz / 1e6, p.satellite.mode.rawValue, p.satellite.kind.badge
            ))
        }
        lines.append("")

        let content = lines.joined(separator: "\n")
        let localReport = Self.mediaFolder.appendingPathComponent("watch_report.md")
        try? content.write(to: localReport, atomically: true, encoding: .utf8)
        if let ext = externalReportURL {
            try? content.write(to: ext, atomically: true, encoding: .utf8)
        }
    }

    private static func slug(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return s.replacingOccurrences(of: " ", with: "_")
            .unicodeScalars
            .map { allowed.contains($0) ? String($0) : "" }
            .joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }
}
