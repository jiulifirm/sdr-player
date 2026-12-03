import AppKit
import Foundation
import Observation
import SDRCore

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var frequency: Double
    var mode: DemodMode
    var bandwidth: Double
}

enum Palette: String, CaseIterable, Identifiable, Codable {
    case classic = "经典"
    case turbo = "Turbo"
    case green = "夜视绿"
    case gray = "灰度"
    var id: String { rawValue }
}

enum SquelchMode: String, CaseIterable, Identifiable, Codable {
    case auto = "智能 (按信噪比)"
    case manual = "手动 (dBFS)"
    case off = "关闭"
    var id: String { rawValue }
}

/// UI-facing radio state. Lives on the main actor; forwards changes to `RadioEngine`.
@MainActor
@Observable
final class RadioController {
    static let shared = RadioController()

    static let stepOptions: [Double] = [10, 50, 100, 500, 1_000, 5_000, 6_250, 8_330, 9_000, 10_000, 12_500, 25_000, 50_000, 100_000, 200_000]
    static let fftOptions = [1024, 2048, 4096, 8192]

    // MARK: Device
    var devices: [SDRDeviceInfo] = []
    var selectedDeviceIndex = 0
    private(set) var isRunning = false
    var errorMessage: String?
    private(set) var tunerGains: [Int] = []
    private(set) var tunerName = ""

    var sampleRate: Double = 2_400_000 {
        didSet { if sampleRate != oldValue && isRunning { restart() } }
    }
    var autoGain = false {
        didSet { engine.setAutoGain(autoGain, manualGain: gainTenthsDb) }
    }
    var gainTenthsDb = 364 {
        didSet { if !autoGain { engine.setGain(tenthsDb: gainTenthsDb) } }
    }
    var ppm = 0 {
        didSet { engine.setPPM(ppm) }
    }
    var biasTee = false {
        didSet { engine.setBiasTee(biasTee) }
    }

    // MARK: Tuning
    private(set) var tunedFrequency: Double = 98_200_000
    private(set) var centerFrequency: Double = 97_900_000
    var mode: DemodMode = .wfm {
        didSet {
            guard mode != oldValue else { return }
            scanner?.cancel()
            bandwidth = mode.defaultBandwidth
            step = mode.defaultStep
            pushConfig()
        }
    }
    var bandwidth: Double = 200_000 {
        didSet { pushConfig() }
    }
    var step: Double = 100_000

    // MARK: Audio & Squelch
    var volume: Double = 0.6 {
        didSet { audio.volume = Float(volume) }
    }
    var muted = false {
        didSet { audio.muted = muted }
    }
    var squelchMode: SquelchMode = .auto {
        didSet { pushConfig() }
    }
    /// Required SNR (dB above channel noise floor) to open auto-squelch.
    var squelchSNR: Double = 7 {
        didSet { pushConfig() }
    }
    /// Manual squelch threshold in dBFS (used when `squelchMode == .manual`).
    var squelchLevel: Double = -50 {
        didSet { pushConfig() }
    }
    var squelchEnabled: Bool {
        get { squelchMode != .off }
        set { squelchMode = newValue ? .auto : .off }
    }
    var stereo = true {
        didSet { pushConfig() }
    }
    var ctcssFilter = true {
        didSet { pushConfig() }
    }

    // MARK: Scanner
    var scanState: ScanState = .idle
    var scanNotice: String?
    /// Required SNR (dB above noise floor) for the band scanner to lock onto a signal.
    var scanSensitivityDb: Double = 9
    /// Seconds to keep holding on a channel after carrier drops before resuming patrol.
    var scanHoldSeconds: Double = 3

    // MARK: Display
    var fftSize = 4096 {
        didSet { pushConfig() }
    }
    var averaging: Double = 0.5 {
        didSet { pushConfig() }
    }
    var minDb: Double = -90
    var maxDb: Double = -30
    var palette: Palette = .classic
    var zoom: Double = 1
    /// Centre of the visible span, relative to the hardware centre frequency.
    var viewOffset: Double = 0
    var hoverFrequency: Double?
    var showSidebar = true
    var showInspector = true
    var inspectorTab: InspectorTab = .controls
    var activeChannelKind: SignalKind?

    // MARK: SSTV Image Decoder
    private(set) var sstvFrame: SSTVFrame?
    private(set) var sstvStatus = "就绪：监听 145.800 / 14.230 MHz 自动识别同步头"
    var sstvSelectedMode: SSTVMode = .robot36
    private(set) var isRunningSSTVDemo = false
    private(set) var lastSSTVImageURL: URL?

    // MARK: Satellite Tracker, 3D Globe & Doppler
    var workspaceLayout: WorkspaceLayout = .waterfall
    var earthEngineMode: EarthEngineMode = .worldWind
    var globeShowClouds = true
    var globeShowAllSatellites = true
    var globeShowLabels = true
    var globeNightLightsBoost: Double = 1.45
    var globeTimeOffsetMinutes: Double = 0

    var simulatedGlobeDate: Date {
        Date().addingTimeInterval(globeTimeOffsetMinutes * 60.0)
    }

    var groundStation: GroundStation = GroundStation.presets[0]
    var satellites: [SatelliteElement] = SatellitePropagator.defaultCatalog
    var selectedSatelliteID: Int = 25544 {
        didSet {
            recomputeOrbitTrack()
            updateSatelliteObservation()
            globeFocusTrigger = abs(globeFocusTrigger) + 1 // aim globe toward newly selected satellite
        }
    }
    private(set) var currentObservation: SatelliteObservation?
    private(set) var currentOrbitTrack: [OrbitTrackPoint] = []
    private(set) var upcomingPasses: [SatellitePass] = []
    var globeFocusTrigger = 0
    var dopplerTracking = false
    private(set) var isFetchingTLE = false
    private(set) var tleStatus: String?
    private var orbitTrackUpdatedAt: Date = .distantPast

    // MARK: Live stats
    private(set) var levelDb: Double = -120
    private(set) var noiseFloorDb: Double = -120
    private(set) var snrDb: Double = 0
    private(set) var squelchOpen = true
    private(set) var stereoLocked = false
    private(set) var dspLoad: Double = 0
    private(set) var droppedBlocks = 0
    /// Fraction of ADC samples at the rails.
    private(set) var clipping: Double = 0
    var isOverloaded: Bool { isRunning && clipping > 0.001 }

    // MARK: Recording
    private(set) var isRecordingAudio = false
    private(set) var isRecordingIQ = false
    private(set) var recordingStarted: Date?
    private(set) var lastRecordingURL: URL?

    // MARK: Bookmarks
    var bookmarks: [Bookmark] = [] {
        didSet { saveBookmarks() }
    }

    let engine = RadioEngine()
    let audio = AudioOutput()
    private let recorder = RecorderBox()
    private let sstvBridge = SSTVBridge()
    private var sstvDemoTask: Task<Void, Never>?
    private var scanner: BandScanner?
    private var statsTimer: Timer?
    private var orbitTimer: Timer?

    static let recordingsFolder = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sdr-player", isDirectory: true)
    private static let tleCacheURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sdr-player/tle_cache.txt")
    private static let customSatURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sdr-player/custom_sats.json")

    private init() {
        loadSettings()
        loadBookmarks()
        loadCachedTLEs()
        scanner = BandScanner(radio: self)
        let audio = audio
        let recorder = recorder
        let sstvBridge = sstvBridge
        sstvBridge.decoder.onHeaderDetected = { mode in
            Task { @MainActor in
                RadioController.shared.sstvStatus = "已识别 \(mode.rawValue) 同步头，正在逐行解码图像…"
                RadioController.shared.showInspector = true
                RadioController.shared.inspectorTab = .sstv
            }
        }
        sstvBridge.decoder.onProgress = { frame in
            Task { @MainActor in
                let rc = RadioController.shared
                rc.sstvFrame = frame
                if frame.isComplete {
                    rc.sstvStatus = "\(frame.mode.rawValue) 图像接收完成（\(frame.width)×\(frame.height)）"
                } else {
                    rc.sstvStatus = "正在解码 \(frame.mode.rawValue)：第 \(frame.completedLines)/\(frame.height) 行"
                }
            }
        }
        engine.audioHandler = { samples in
            audio.write(samples)
            recorder.write(samples)
            sstvBridge.feed(interleavedStereo: samples)
        }
        audio.volume = Float(volume)
        refreshDevices()
        recomputePasses()
        recomputeOrbitTrack()
        updateSatelliteObservation()
        startOrbitTimer()
    }

    // MARK: - Derived

    var currentBand: BandPreset? { BandPlan.band(containing: tunedFrequency) }

    var currentSignalKind: SignalKind {
        activeChannelKind ?? BandPlan.signalKind(at: tunedFrequency)
    }

    var selectedSatellite: SatelliteElement? {
        satellites.first { $0.noradID == selectedSatelliteID } ?? satellites.first
    }

    var visibleSpan: Double { sampleRate / zoom }

    var visibleRange: ClosedRange<Double> {
        let span = visibleSpan
        let limit = (sampleRate - span) / 2
        let offset = min(max(viewOffset, -limit), limit)
        let mid = centerFrequency + offset
        return (mid - span / 2)...(mid + span / 2)
    }

    var passbandRange: ClosedRange<Double> {
        let pb = mode.passband(bandwidth: bandwidth)
        return (tunedFrequency + pb.low)...(tunedFrequency + pb.high)
    }

    // MARK: - Device lifecycle

    func refreshDevices() {
        devices = RtlSdrDevice.enumerate()
        if selectedDeviceIndex >= devices.count { selectedDeviceIndex = 0 }
    }

    func toggleRunning() {
        isRunning ? stop() : start()
    }

    func start() {
        refreshDevices()
        guard !devices.isEmpty else {
            errorMessage = SDRError.noDevice.errorDescription
            return
        }
        do {
            try audio.start()
            var settings = DeviceSettings()
            settings.sampleRate = sampleRate
            settings.centerFrequency = centerFrequency
            settings.autoGain = autoGain
            settings.gainTenthsDb = gainTenthsDb
            settings.ppm = ppm
            settings.biasTee = biasTee
            try engine.start(deviceIndex: selectedDeviceIndex, settings: settings, config: makeConfig())
            tunerGains = engine.tunerGains
            tunerName = engine.tunerName
            if !tunerGains.isEmpty, !tunerGains.contains(gainTenthsDb) {
                gainTenthsDb = tunerGains.min { abs($0 - gainTenthsDb) < abs($1 - gainTenthsDb) }!
            }
            isRunning = true
            tune(to: tunedFrequency)
            startStatsTimer()
        } catch {
            NSLog("sdr-player: start failed: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
            engine.stop()
            audio.stop()
        }
    }

    func stop() {
        scanner?.cancel()
        stopAudioRecording()
        stopIQRecording()
        statsTimer?.invalidate()
        statsTimer = nil
        engine.stop()
        audio.stop()
        biasTee = false
        isRunning = false
        levelDb = -120
        noiseFloorDb = -120
        snrDb = 0
        stereoLocked = false
        saveSettings()
    }

    func shutdown() {
        if isRunning { stop() }
        saveSettings()
    }

    private func restart() {
        stop()
        start()
    }

    // MARK: - Tuning & Scanning

    func tune(to frequency: Double, snap: Bool = false, cancelScan: Bool = true, keepDoppler: Bool = false) {
        if cancelScan {
            scanner?.cancel()
            scanNotice = nil
        }
        if !keepDoppler {
            dopplerTracking = false
        }
        var f = min(max(frequency, RtlSdrDevice.minFrequency), RtlSdrDevice.maxFrequency)
        if snap, step > 0 { f = (f / step).rounded() * step }
        if abs(f - tunedFrequency) > 20_000 {
            activeChannelKind = nil
        }
        tunedFrequency = f

        if !TuningPlanner.centerIsValid(centerFrequency, tuned: f, sampleRate: sampleRate, mode: mode, bandwidth: bandwidth) {
            let newCenter = TuningPlanner.center(for: f, sampleRate: sampleRate, mode: mode, bandwidth: bandwidth)
            centerFrequency = newCenter
            engine.setCenterFrequency(newCenter)
            viewOffset = zoom > 1 ? f - newCenter : 0
        }
        if zoom > 1, !visibleRange.contains(f) {
            viewOffset = f - centerFrequency
        }
        pushConfig()
    }

    func seekNext() { scanner?.seek(direction: 1) }
    func seekPrevious() { scanner?.seek(direction: -1) }
    func toggleScanPatrol() { scanner?.togglePatrol() }
    func stopScan() { scanner?.cancel() }

    func setHardwareCenterForScan(_ center: Double) {
        centerFrequency = center
        viewOffset = 0
        engine.setCenterFrequency(center)
        pushConfig()
    }

    func setScannerSilent(_ silent: Bool) {
        audio.scannerSilent = silent
    }

    func nudge(_ steps: Int) {
        tune(to: tunedFrequency + Double(steps) * step, snap: true)
    }

    func apply(band: BandPreset) {
        mode = band.mode
        bandwidth = band.bandwidth
        step = band.step
        activeChannelKind = band.kind
        tune(to: band.defaultFrequency)
        if band.kind == .sstv {
            showInspector = true
            inspectorTab = .sstv
        } else if BandPlan.group(of: band)?.category == .satellite {
            showInspector = true
            inspectorTab = .satellite
        }
    }

    func apply(channel: ChannelPreset, in band: BandPreset) {
        mode = channel.mode ?? band.mode
        bandwidth = channel.bandwidth ?? band.bandwidth
        step = band.step
        activeChannelKind = channel.kind
        tune(to: channel.frequency)
        if let norad = channel.noradID, satellites.contains(where: { $0.noradID == norad }) {
            selectedSatelliteID = norad
        }
        if channel.kind == .sstv {
            showInspector = true
            inspectorTab = .sstv
        } else if channel.noradID != nil {
            showInspector = true
            inspectorTab = .satellite
        }
    }

    func apply(bookmark: Bookmark) {
        mode = bookmark.mode
        bandwidth = bookmark.bandwidth
        tune(to: bookmark.frequency)
    }

    func addBookmark() {
        let name = "\(FrequencyFormat.short(tunedFrequency)) \(mode.rawValue)"
        bookmarks.append(Bookmark(name: name, frequency: tunedFrequency, mode: mode, bandwidth: bandwidth))
    }

    func setZoom(_ newZoom: Double, anchor: Double? = nil) {
        let clamped = min(max(newZoom, 1), 64)
        let anchorFreq = anchor ?? tunedFrequency
        let oldRange = visibleRange
        let fraction = (anchorFreq - oldRange.lowerBound) / (oldRange.upperBound - oldRange.lowerBound)
        zoom = clamped
        let span = visibleSpan
        let newLow = anchorFreq - fraction * span
        viewOffset = clamped == 1 ? 0 : newLow + span / 2 - centerFrequency
        let limit = (sampleRate - span) / 2
        viewOffset = min(max(viewOffset, -limit), limit)
    }

    func pan(byFraction fraction: Double) {
        let limit = (sampleRate - visibleSpan) / 2
        viewOffset = min(max(viewOffset + fraction * visibleSpan, -limit), limit)
    }

    func autoRange() {
        guard let frame = engine.spectrumStore.latestFrame() else { return }
        let sorted = frame.db.sorted()
        let floor = Double(sorted[sorted.count / 10])
        let peak = Double(sorted[sorted.count - 1])
        minDb = (floor - 8).rounded()
        maxDb = max(peak + 6, minDb + 30).rounded()
    }

    // MARK: - Recording

    func toggleAudioRecording() {
        isRecordingAudio ? stopAudioRecording() : startAudioRecording()
    }

    func startAudioRecording() {
        guard isRunning else { return }
        let url = Self.recordingsFolder.appendingPathComponent("\(fileStem())_audio.wav")
        do {
            recorder.writer = try WAVWriter(url: url, sampleRate: 48_000, channels: 2)
            isRecordingAudio = true
            recordingStarted = Date()
            lastRecordingURL = url
        } catch {
            errorMessage = "无法创建录音文件：\(error.localizedDescription)"
        }
    }

    func stopAudioRecording() {
        guard isRecordingAudio else { return }
        recorder.writer?.close()
        recorder.writer = nil
        isRecordingAudio = false
        if !isRecordingIQ { recordingStarted = nil }
    }

    func toggleIQRecording() {
        isRecordingIQ ? stopIQRecording() : startIQRecording()
    }

    func startIQRecording() {
        guard isRunning else { return }
        let rate = Int(sampleRate / 1_000)
        let url = Self.recordingsFolder.appendingPathComponent("\(fileStem())_\(rate)ksps_\(Int(centerFrequency))Hz.cu8")
        do {
            try engine.startIQRecording(to: url)
            isRecordingIQ = true
            recordingStarted = Date()
            lastRecordingURL = url
        } catch {
            errorMessage = "无法创建 IQ 文件：\(error.localizedDescription)"
        }
    }

    func stopIQRecording() {
        guard isRecordingIQ else { return }
        engine.stopIQRecording()
        isRecordingIQ = false
        if !isRecordingAudio { recordingStarted = nil }
    }

    func revealRecordings() {
        try? FileManager.default.createDirectory(at: Self.recordingsFolder, withIntermediateDirectories: true)
        if let url = lastRecordingURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(Self.recordingsFolder)
        }
    }

    private func fileStem() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let mhz = String(format: "%.4fMHz", tunedFrequency / 1e6)
        return "\(formatter.string(from: Date()))_\(mhz)_\(mode.rawValue)"
    }

    // MARK: - Engine sync

    private func makeConfig() -> RadioConfig {
        var c = RadioConfig()
        c.mode = mode
        c.bandwidth = bandwidth
        c.centerFrequency = centerFrequency
        c.offset = tunedFrequency - centerFrequency
        switch squelchMode {
        case .auto:
            c.squelchSNR = squelchSNR
            c.squelchDb = nil
        case .manual:
            c.squelchSNR = nil
            c.squelchDb = squelchLevel
        case .off:
            c.squelchSNR = nil
            c.squelchDb = nil
        }
        c.stereo = stereo
        c.ctcssFilter = ctcssFilter
        c.fftSize = fftSize
        c.spectrumAveraging = Float(averaging)
        return c
    }

    private func pushConfig() {
        let c = makeConfig()
        engine.updateConfig { $0 = c }
    }

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollStats() }
        }
    }

    private func pollStats() {
        let s = engine.stats
        levelDb = s.levelDb
        noiseFloorDb = s.noiseFloorDb
        snrDb = s.snrDb
        squelchOpen = s.squelchOpen
        stereoLocked = s.stereoLocked
        dspLoad = s.dspLoad
        clipping = s.clipping
        droppedBlocks = engine.droppedBlockCount
    }

    // MARK: - Persistence

    private let defaults = UserDefaults.standard

    private func saveSettings() {
        let d: [String: Any] = [
            "tuned": tunedFrequency, "center": centerFrequency, "mode": mode.rawValue, "bandwidth": bandwidth,
            "step": step, "sampleRate": sampleRate, "autoGain": autoGain, "gain": gainTenthsDb, "ppm": ppm,
            "volume": volume, "squelchMode": squelchMode.rawValue, "squelchSNR": squelchSNR,
            "squelchLevel": squelchLevel, "scanSensitivityDb": scanSensitivityDb, "scanHoldSeconds": scanHoldSeconds,
            "stereo": stereo, "ctcss": ctcssFilter, "fft": fftSize, "averaging": averaging,
            "minDb": minDb, "maxDb": maxDb, "palette": palette.rawValue,
        ]
        defaults.set(d, forKey: "settings")
    }

    private func loadSettings() {
        guard let d = defaults.dictionary(forKey: "settings") else { return }
        if let v = d["mode"] as? String, let m = DemodMode(rawValue: v) { mode = m }
        if let v = d["bandwidth"] as? Double { bandwidth = v }
        if let v = d["step"] as? Double { step = v }
        if let v = d["sampleRate"] as? Double, RadioPipeline.supportedSampleRates.contains(v) { sampleRate = v }
        if let v = d["autoGain"] as? Bool { autoGain = v }
        if let v = d["gain"] as? Int { gainTenthsDb = v }
        if let v = d["ppm"] as? Int { ppm = v }
        if let v = d["volume"] as? Double { volume = v }
        if let v = d["squelchMode"] as? String, let sm = SquelchMode(rawValue: v) { squelchMode = sm }
        if let v = d["squelchSNR"] as? Double { squelchSNR = v }
        if let v = d["squelchLevel"] as? Double { squelchLevel = v }
        if let v = d["scanSensitivityDb"] as? Double { scanSensitivityDb = v }
        if let v = d["scanHoldSeconds"] as? Double { scanHoldSeconds = v }
        if let v = d["stereo"] as? Bool { stereo = v }
        if let v = d["ctcss"] as? Bool { ctcssFilter = v }
        if let v = d["fft"] as? Int, Self.fftOptions.contains(v) { fftSize = v }
        if let v = d["averaging"] as? Double { averaging = v }
        if let v = d["minDb"] as? Double { minDb = v }
        if let v = d["maxDb"] as? Double { maxDb = v }
        if let v = d["palette"] as? String, let p = Palette(rawValue: v) { palette = p }
        if let v = d["center"] as? Double { centerFrequency = v }
        if let v = d["tuned"] as? Double { tunedFrequency = v }
        if let stationData = defaults.data(forKey: "groundStation"),
           let st = try? JSONDecoder().decode(GroundStation.self, from: stationData) {
            groundStation = st
        }
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) { defaults.set(data, forKey: "bookmarks") }
    }

    private func loadBookmarks() {
        if let data = defaults.data(forKey: "bookmarks"),
           let list = try? JSONDecoder().decode([Bookmark].self, from: data) {
            bookmarks = list
        }
    }

    // MARK: - SSTV Controls

    func tuneSSTVPreset(hz: Double, mode: DemodMode, bw: Double) {
        self.mode = mode
        bandwidth = bw
        activeChannelKind = .sstv
        tune(to: hz)
    }

    func forceStartSSTV() {
        sstvBridge.decoder.forceStart(mode: sstvSelectedMode)
        sstvStatus = "已手动启动 \(sstvSelectedMode.rawValue) 逐行解码…"
    }

    func clearSSTV() {
        stopSSTVDemo()
        sstvBridge.decoder.reset()
        sstvFrame = nil
        sstvStatus = "画布已清空，等待 SSTV 同步头…"
    }

    func toggleSSTVDemo() {
        isRunningSSTVDemo ? stopSSTVDemo() : startSSTVDemo(mode: .robot36)
    }

    func startSSTVDemo(mode: SSTVMode = .robot36) {
        stopSSTVDemo()
        sstvBridge.demoActive = true
        sstvBridge.decoder.reset()
        sstvFrame = nil
        isRunningSSTVDemo = true
        sstvStatus = "正在生成并解码内置太空测试图（\(mode.rawValue)，3× 加速预览）…"
        let bridge = sstvBridge
        sstvDemoTask = Task.detached(priority: .userInitiated) {
            let waveform = SSTVTestSignal.synthesize(mode: mode, sampleRate: SSTVDecoder.inputRate)
            let chunk = 4_800 // 100 ms of audio per chunk
            var offset = 0
            while offset < waveform.count && !Task.isCancelled {
                let end = min(waveform.count, offset + chunk)
                bridge.decoder.feed(mono: Array(waveform[offset..<end]))
                offset = end
                // 3x speed (~33 ms per 100 ms of SSTV audio -> full 240-line space image in ~12s)
                try? await Task.sleep(nanoseconds: 32_000_000)
            }
            bridge.demoActive = false
            await MainActor.run {
                RadioController.shared.isRunningSSTVDemo = false
            }
        }
    }

    func stopSSTVDemo() {
        sstvDemoTask?.cancel()
        sstvDemoTask = nil
        sstvBridge.demoActive = false
        isRunningSSTVDemo = false
    }

    @discardableResult
    func saveSSTVImage() -> URL? {
        guard let frame = sstvFrame, let cg = SSTVPanelView.makeCGImage(from: frame) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        let name = "SSTV_\(fmt.string(from: Date()))_\(frame.mode.rawValue.replacingOccurrences(of: " ", with: "")).png"
        let url = Self.recordingsFolder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: Self.recordingsFolder, withIntermediateDirectories: true)
            try png.write(to: url)
            lastSSTVImageURL = url
            return url
        } catch {
            errorMessage = "保存图片失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - Satellite Pass & Auto-Doppler

    func setGroundStation(_ station: GroundStation) {
        groundStation = station
        if let data = try? JSONEncoder().encode(station) {
            defaults.set(data, forKey: "groundStation")
        }
        recomputePasses()
        updateSatelliteObservation()
    }

    func selectAndTuneSatellite(_ sat: SatelliteElement) {
        selectedSatelliteID = sat.noradID
        mode = sat.mode
        bandwidth = sat.bandwidth
        activeChannelKind = sat.kind
        let targetHz: Double
        if dopplerTracking, let obs = SatellitePropagator.observe(sat, from: groundStation, at: Date()) {
            targetHz = obs.dopplerFrequency(nominalHz: sat.downlinkHz)
        } else {
            targetHz = sat.downlinkHz
        }
        tune(to: targetHz, keepDoppler: true)
        if sat.kind == .sstv {
            showInspector = true
            inspectorTab = .sstv
        }
    }

    func recomputePasses() {
        upcomingPasses = SatellitePropagator.predictPasses(
            for: satellites, station: groundStation, from: Date(), hours: 24, minElevationDeg: 15
        )
    }

    func refreshTLEs() {
        guard !isFetchingTLE else { return }
        isFetchingTLE = true
        tleStatus = "正在从 CelesTrak 更新…"
        let snapshot = satellites
        Task {
            do {
                let ids = snapshot.map { String($0.noradID) }.joined(separator: ",")
                let url = URL(string: "https://celestrak.org/NORAD/elements/gp.php?CATNR=\(ids)&FORMAT=tle")!
                var req = URLRequest(url: url)
                req.timeoutInterval = 12
                let (data, _) = try await URLSession.shared.data(for: req)
                if let text = String(data: data, encoding: .utf8), text.contains("1 ") {
                    try? FileManager.default.createDirectory(at: Self.tleCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? text.write(to: Self.tleCacheURL, atomically: true, encoding: .utf8)
                    let updated = SatellitePropagator.applyTLEText(text, to: snapshot)
                    await MainActor.run {
                        self.satellites = updated
                        self.recomputePasses()
                        self.recomputeOrbitTrack()
                        self.updateSatelliteObservation()
                        self.tleStatus = "星历已更新"
                        self.isFetchingTLE = false
                    }
                    return
                }
                await MainActor.run {
                    self.tleStatus = "使用内置星历"
                    self.isFetchingTLE = false
                }
            } catch {
                await MainActor.run {
                    self.tleStatus = "离线（使用内置星历）"
                    self.isFetchingTLE = false
                }
            }
        }
    }

    private func loadCachedTLEs() {
        if let data = try? Data(contentsOf: Self.customSatURL),
           let custom = try? JSONDecoder().decode([SatelliteElement].self, from: data) {
            for s in custom where !satellites.contains(where: { $0.noradID == s.noradID }) {
                satellites.append(s)
            }
        }
        if let text = try? String(contentsOf: Self.tleCacheURL, encoding: .utf8) {
            satellites = SatellitePropagator.applyTLEText(text, to: satellites)
            tleStatus = "已加载本地星历"
        }
    }

    func focusGlobeOnSatellite() {
        globeFocusTrigger = abs(globeFocusTrigger) + 1
    }

    func focusGlobeOnStation() {
        globeFocusTrigger = -(abs(globeFocusTrigger) + 1)
    }

    @discardableResult
    func addCustomSatellite(tleText: String, name: String, downlinkMHz: Double, mode: DemodMode, kind: SignalKind) -> Bool {
        guard let element = SatellitePropagator.parseCustomTLE(
            tleText: tleText, fallbackName: name, downlinkMHz: downlinkMHz, mode: mode, kind: kind
        ) else {
            return false
        }
        if let idx = satellites.firstIndex(where: { $0.noradID == element.noradID }) {
            satellites[idx] = element
        } else {
            satellites.append(element)
        }
        let defaultIDs = Set(SatellitePropagator.defaultCatalog.map(\.noradID))
        let customs = satellites.filter { !defaultIDs.contains($0.noradID) }
        try? FileManager.default.createDirectory(at: Self.customSatURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(customs) {
            try? data.write(to: Self.customSatURL)
        }
        selectedSatelliteID = element.noradID
        recomputePasses()
        recomputeOrbitTrack()
        updateSatelliteObservation()
        return true
    }

    private func recomputeOrbitTrack() {
        guard let sat = selectedSatellite else { return }
        currentOrbitTrack = SatellitePropagator.orbitTrack(for: sat, around: Date())
        orbitTrackUpdatedAt = Date()
    }

    private func startOrbitTimer() {
        orbitTimer?.invalidate()
        orbitTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSatelliteObservation() }
        }
    }

    private func updateSatelliteObservation() {
        guard let sat = selectedSatellite else { return }
        let now = Date()
        if now.timeIntervalSince(orbitTrackUpdatedAt) > 30 {
            recomputeOrbitTrack()
        }
        let obs = SatellitePropagator.observe(sat, from: groundStation, at: now)
        currentObservation = obs
        if dopplerTracking, let obs {
            let shifted = obs.dopplerFrequency(nominalHz: sat.downlinkHz)
            if abs(shifted - tunedFrequency) >= 25 {
                tune(to: shifted, cancelScan: false, keepDoppler: true)
            }
        }
    }
}

/// Feeds live demodulated audio into `SSTVDecoder` from the DSP thread without blocking audio output.
final class SSTVBridge: @unchecked Sendable {
    let decoder = SSTVDecoder()
    private let lock = NSLock()
    private var _demoActive = false

    var demoActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _demoActive }
        set { lock.lock(); _demoActive = newValue; lock.unlock() }
    }

    func feed(interleavedStereo samples: [Float]) {
        guard !demoActive else { return }
        let frames = samples.count / 2
        guard frames > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            mono[i] = 0.5 * (samples[2 * i] + samples[2 * i + 1])
        }
        decoder.feed(mono: mono)
    }
}

/// Holds the active WAV writer; written from the DSP thread.
final class RecorderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _writer: WAVWriter?

    var writer: WAVWriter? {
        get { lock.lock(); defer { lock.unlock() }; return _writer }
        set { lock.lock(); _writer = newValue; lock.unlock() }
    }

    func write(_ samples: [Float]) {
        writer?.write(interleaved: samples)
    }
}
