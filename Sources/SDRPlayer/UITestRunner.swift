import AppKit
import SDRCore

/// Window snapshot that also captures the Metal waterfall (debug / UI test helper).
@MainActor
enum WindowSnapshot {
    static func save(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let mtk = findView(containing: "MTKView", in: view), let image = WaterfallRenderer.current?.renderImage(scale: 2),
           let context = NSGraphicsContext(bitmapImageRep: rep) {
            drawOverlay(image, over: mtk, in: view, context: context)
        }
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            for scn in findAllSCNViews(in: view) {
                if let globeImg = (scn.coordinator ?? GlobeCoordinator.current)?.renderSnapshot(scale: 2) {
                    drawOverlay(globeImg, over: scn, in: view, context: context)
                }
            }
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    private static func drawOverlay(_ image: CGImage, over subview: NSView, in root: NSView, context: NSGraphicsContext) {
        let frame = subview.convert(subview.bounds, to: root)
        let rect = root.isFlipped
            ? NSRect(x: frame.minX, y: root.bounds.height - frame.maxY, width: frame.width, height: frame.height)
            : frame
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.draw(image, in: rect)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func findView(containing typeSubstring: String, in view: NSView) -> NSView? {
        if String(describing: type(of: view)).contains(typeSubstring) { return view }
        for sub in view.subviews {
            if let found = findView(containing: typeSubstring, in: sub) { return found }
        }
        return nil
    }

    private static func findAllSCNViews(in view: NSView) -> [InteractiveSCNView] {
        var out: [InteractiveSCNView] = []
        if let scn = view as? InteractiveSCNView, !scn.isHidden, scn.bounds.width > 4, scn.bounds.height > 4 {
            out.append(scn)
        }
        for sub in view.subviews {
            out.append(contentsOf: findAllSCNViews(in: sub))
        }
        return out
    }
}

/// `sdr-player --ui-test <dir>`: drives the real app through its main features and writes
/// screenshots plus a log to `<dir>`. User settings and bookmarks are restored afterwards.
@MainActor
final class UITestRunner {
    private let radio = RadioController.shared
    private let folder: URL
    private var passed = 0
    private var failed = 0
    private var log: [String] = []

    init(folder: URL) {
        self.folder = folder
    }

    private func check(_ ok: Bool, _ message: String) {
        let line = (ok ? "  ✅ " : "  ❌ ") + message
        print(line)
        log.append(line)
        if ok { passed += 1 } else { failed += 1 }
    }

    private func section(_ title: String) {
        print("▶ \(title)")
        log.append("▶ \(title)")
    }

    private func wait(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    private func shot(_ name: String) {
        WindowSnapshot.save(to: folder.appendingPathComponent("\(name).png"))
    }

    private func band(_ id: String) -> BandPreset {
        BandPlan.allBands.first { $0.id == id }!
    }

    func run() async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let savedSettings = defaults.dictionary(forKey: "settings")
        let savedBookmarks = defaults.data(forKey: "bookmarks")
        let originalBookmarks = radio.bookmarks
        let wasMuted = radio.muted
        radio.muted = true // keep the test quiet; the audio path still runs

        await wait(1.5)
        section("启动")
        radio.apply(band: band("fm"))
        radio.start()
        await wait(3)
        check(radio.isRunning, "设备已启动：\(radio.engine.deviceInfo?.displayName ?? "-")")
        check(radio.mode == .wfm && radio.tunedFrequency == 98_200_000, "调频预设：98.2 MHz WFM")
        check(radio.stereoLocked, "立体声导频锁定")
        check(radio.levelDb > -45, String(format: "信号电平 %.1f dBFS", radio.levelDb))
        check(radio.engine.spectrumStore.latestFrame()?.db.count == radio.fftSize, "频谱帧长度 = FFT 点数 \(radio.fftSize)")
        shot("01_fm_stereo")

        section("频段预设")
        radio.apply(band: band("ham70"))
        await wait(2)
        check(radio.mode == .nfm && radio.bandwidth == 12_500 && radio.tunedFrequency == 438_500_000,
              "70cm：NFM 12.5 kHz @ 438.500 MHz")
        check(abs(radio.tunedFrequency - radio.centerFrequency) >= 6_250 + 5_000, "调谐点避开中心直流尖峰")
        check(radio.visibleRange.contains(radio.tunedFrequency), "调谐点位于可视范围内")
        shot("02_70cm_nfm")

        radio.apply(band: band("mw"))
        await wait(2)
        check(radio.mode == .am && radio.tunedFrequency == 639_000, "中波：AM @ 639 kHz（V4 上变频路径）")
        check(radio.centerFrequency >= TuningPlanner.minimumCenter(sampleRate: radio.sampleRate),
              String(format: "硬件中心 %.3f MHz（0 Hz 本振泄漏位于采样带宽之外）", radio.centerFrequency / 1e6))
        check(!radio.isOverloaded, String(format: "中波 ADC 无过载（削波 %.3f%%）", radio.clipping * 100))
        let before = radio.tunedFrequency
        radio.nudge(3)
        check(radio.tunedFrequency == before + 27_000, "步进调谐 +3 × 9 kHz → \(Int(radio.tunedFrequency / 1000)) kHz")
        shot("03_mw_am")

        section("频率输入与边界")
        radio.tune(to: FrequencyFormat.parse("121.5")!)
        check(radio.tunedFrequency == 121_500_000, "输入 \"121.5\" → 121.500 MHz")
        radio.tune(to: 5_000_000_000)
        check(radio.tunedFrequency == RtlSdrDevice.maxFrequency, "超上限被限制到 1766 MHz")
        radio.tune(to: 10_000)
        check(radio.tunedFrequency == RtlSdrDevice.minFrequency, "低于下限被限制到 0.5 MHz")
        radio.apply(band: band("air"))
        await wait(1)

        section("解调模式切换")
        for mode in DemodMode.allCases {
            radio.mode = mode
            await wait(0.8)
            let pb = radio.passbandRange
            check(radio.bandwidth == mode.defaultBandwidth && radio.isRunning && radio.dspLoad < 0.5,
                  String(format: "%@：带宽 %@，通带 %+.0f…%+.0f Hz，DSP %.0f%%", mode.rawValue,
                         FrequencyFormat.bandwidth(radio.bandwidth), pb.lowerBound - radio.tunedFrequency,
                         pb.upperBound - radio.tunedFrequency, radio.dspLoad * 100))
        }
        radio.mode = .usb
        check(radio.passbandRange.lowerBound > radio.tunedFrequency, "USB 通带位于调谐点上方")
        radio.mode = .lsb
        check(radio.passbandRange.upperBound < radio.tunedFrequency, "LSB 通带位于调谐点下方")

        section("缩放与平移")
        radio.apply(band: band("fm"))
        await wait(1)
        radio.setZoom(4)
        check(abs((radio.visibleRange.upperBound - radio.visibleRange.lowerBound) - radio.sampleRate / 4) < 1, "×4 缩放：可视跨度 600 kHz")
        check(radio.visibleRange.contains(radio.tunedFrequency), "缩放围绕调谐点")
        radio.pan(byFraction: 10)
        let full = (radio.centerFrequency - radio.sampleRate / 2)...(radio.centerFrequency + radio.sampleRate / 2)
        check(full.contains(radio.visibleRange.lowerBound) && full.contains(radio.visibleRange.upperBound), "平移不超出采样带宽")
        await wait(1.5)
        shot("04_zoom4x")
        radio.setZoom(1)
        check(radio.viewOffset == 0, "恢复全景")

        section("智能静噪与手动静噪")
        radio.squelchMode = .auto
        radio.squelchSNR = 7
        await wait(0.8)
        check(radio.squelchOpen && radio.snrDb > 8, String(format: "智能静噪：98.2 MHz 强台自动开锁（SNR %+.1f dB）", radio.snrDb))
        radio.apply(band: band("air"))
        await wait(1.0)
        check(!radio.squelchOpen, String(format: "智能静噪：121.5 MHz 空频道自动静音（SNR %+.1f dB）", radio.snrDb))

        radio.apply(band: band("fm"))
        await wait(0.8)
        radio.squelchMode = .manual
        radio.squelchLevel = 0
        await wait(1.0)
        check(!radio.squelchOpen, "手动门限 0 dBFS：静噪关闭音频")
        radio.squelchLevel = -100
        await wait(0.8)
        check(radio.squelchOpen, "手动门限 -100 dBFS：静噪打开")
        radio.squelchMode = .auto

        section("一键自动搜台")
        radio.tune(to: 93_000_000)
        await wait(0.6)
        radio.seekNext()
        var waited = 0.0
        while radio.scanState.isActive && waited < 10 {
            await wait(0.25)
            waited += 0.25
        }
        check(!radio.scanState.isActive && radio.tunedFrequency != 93_000_000 && radio.snrDb >= 6,
              String(format: "从 93.0 MHz 自动搜到电台 %@（SNR %+.1f dB）", FrequencyFormat.short(radio.tunedFrequency), radio.snrDb))
        radio.tune(to: 98_200_000)
        await wait(0.6)

        section("书签")
        let count = radio.bookmarks.count
        radio.addBookmark()
        check(radio.bookmarks.count == count + 1, "添加书签：\(radio.bookmarks.last?.name ?? "")")
        radio.apply(band: band("ham2"))
        if let mark = radio.bookmarks.last { radio.apply(bookmark: mark) }
        check(radio.tunedFrequency == 98_200_000 && radio.mode == .wfm, "点击书签回到 98.2 MHz WFM")
        await wait(1)
        shot("05_bookmark")

        section("FFT 与色板")
        radio.fftSize = 8192
        radio.palette = .turbo
        await wait(1.5)
        check(radio.engine.spectrumStore.latestFrame()?.db.count == 8192, "FFT 8192 点生效")
        shot("06_fft8192_turbo")
        radio.fftSize = 4096
        radio.palette = .classic

        section("录音")
        radio.startAudioRecording()
        await wait(2)
        let wav = radio.lastRecordingURL
        radio.stopAudioRecording()
        let wavSize = wav.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        check(wavSize > 300_000, "WAV 录音 \(wav?.lastPathComponent ?? "-")（\(wavSize / 1024) KB）")
        radio.startIQRecording()
        await wait(1)
        let iq = radio.lastRecordingURL
        radio.stopIQRecording()
        let iqSize = iq.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        check(iqSize > 3_000_000, "IQ 录制 \(iq?.lastPathComponent ?? "-")（\(iqSize / 1_000_000) MB）")
        for url in [wav, iq].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) }

        section("卫星分类、过境预报与 SSTV 太空传图")
        radio.apply(band: band("iss"))
        await wait(0.8)
        check(radio.currentSignalKind == .sstv && radio.inspectorTab == .sstv, "点击 ISS 自动切至「传图」面板并识别为 SSTV 制式")
        radio.startSSTVDemo(mode: .robot36)
        await wait(6.0)
        check((radio.sstvFrame?.completedLines ?? 0) >= 60,
              "SSTV 太空测试图实时解码：已画出 \(radio.sstvFrame?.completedLines ?? 0)/240 行")
        shot("08_sstv_space_decode")
        if let savedPng = radio.saveSSTVImage() {
            let sz = (try? FileManager.default.attributesOfItem(atPath: savedPng.path)[.size] as? Int) ?? 0
            check(sz > 5_000, "SSTV 导出 PNG 成功（\(sz / 1024) KB）")
            try? FileManager.default.removeItem(at: savedPng)
            radio.clearSSTV()
        } else {
            check(false, "SSTV 导出 PNG 失败")
        }

        radio.apply(band: band("wxsat"))
        await wait(1.2)
        check(radio.currentSignalKind == .digitalImage && radio.inspectorTab == .satellite,
              "点击 137 MHz 气象卫星自动切至「卫星」面板并提示数字云图码流")
        check(!radio.upcomingPasses.isEmpty, "卫星面板已生成 \(radio.upcomingPasses.count) 条未来 24 小时过境预报")
        check(radio.currentOrbitTrack.count >= 48, "3D 地球仪已计算 \(radio.currentOrbitTrack.count) 个三维轨道采样点")
        shot("09_satellite_globe")

        // Full-stage WorldWind 4K PBR Globe & Split-stage Earth + Waterfall
        radio.workspaceLayout = .fullEarth
        radio.selectedSatelliteID = 25544
        radio.focusGlobeOnStation()
        await wait(1.5)
        check(EarthAssets.image("earth_day.jpg") != nil && EarthAssets.image("earth_night.jpg") != nil,
              "已加载内置 4K NASA Blue Marble 日间与 Black Marble 夜景贴图")
        shot("10_full_worldwind_globe")

        // Verify Flyover 3D Map engine mounts cleanly
        radio.earthEngineMode = .flyoverMap
        await wait(1.2)
        check(radio.earthEngineMode == .flyoverMap, "已切换至 3D 实景街道级地图引擎")
        radio.earthEngineMode = .worldWind

        // Time-scrubbing +90 min preview in Split-stage (Earth + live FM Waterfall)
        radio.apply(band: band("fm"))
        radio.tune(to: 98_200_000)
        radio.inspectorTab = .satellite
        radio.selectedSatelliteID = 25544
        radio.globeTimeOffsetMinutes = 90
        radio.workspaceLayout = .splitEarth
        radio.focusGlobeOnSatellite()
        await wait(1.5)
        shot("11_split_earth_waterfall")
        radio.globeTimeOffsetMinutes = 0
        radio.workspaceLayout = .waterfall
        radio.inspectorTab = .controls
        await wait(0.6)

        section("采样率切换（自动重启设备）")
        radio.apply(band: band("fm"))
        radio.tune(to: 98_200_000)
        radio.sampleRate = 1_440_000
        await wait(2.5)
        check(radio.isRunning && radio.engine.spectrumStore.latestFrame()?.sampleRate == 1_440_000, "1.44 MS/s 重启成功")
        check(radio.stereoLocked, "1.44 MS/s 下立体声仍锁定")
        shot("07_rate_1440k")
        radio.sampleRate = 2_400_000
        await wait(2)
        check(radio.isRunning, "切回 2.4 MS/s")
        check(radio.droppedBlocks == 0, "全程丢包 \(radio.droppedBlocks)")

        section("停止")
        radio.stop()
        await wait(0.5)
        check(!radio.isRunning && !radio.biasTee, "已停止，Bias-T 关闭")
        radio.start()
        await wait(1.5)
        check(radio.isRunning, "再次启动成功")
        radio.stop()

        // Restore user state.
        radio.muted = wasMuted
        radio.bookmarks = originalBookmarks
        if let savedSettings { defaults.set(savedSettings, forKey: "settings") } else { defaults.removeObject(forKey: "settings") }
        if let savedBookmarks { defaults.set(savedBookmarks, forKey: "bookmarks") } else { defaults.removeObject(forKey: "bookmarks") }

        let summary = "界面测试：\(passed) 通过，\(failed) 失败"
        print(summary)
        log.append(summary)
        try? log.joined(separator: "\n").write(to: folder.appendingPathComponent("ui-test.log"), atomically: true, encoding: .utf8)
        exit(failed == 0 ? 0 : 1)
    }
}
