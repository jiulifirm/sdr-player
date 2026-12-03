import Foundation
import SDRCore

/// Collects audio delivered by the engine during a measurement window.
final class AudioProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var sumSquares = 0.0
    private var peak: Float = 0

    func reset() {
        lock.lock(); frames = 0; sumSquares = 0; peak = 0; lock.unlock()
    }

    func add(_ stereo: [Float]) {
        var s = 0.0
        var p: Float = 0
        for v in stereo { s += Double(v * v); p = max(p, abs(v)) }
        lock.lock()
        frames += stereo.count / 2
        sumSquares += s
        peak = max(peak, p)
        lock.unlock()
    }

    func read() -> (frames: Int, rms: Double, peak: Float) {
        lock.lock(); defer { lock.unlock() }
        let rms = frames > 0 ? sqrt(sumSquares / Double(frames * 2)) : 0
        return (frames, rms, peak)
    }
}

/// `sdr-selftest --hardware`: exercises the real RTL-SDR across bands, sample rates and recording.
func hardwareSuite() {
    print("\n▶ 真机：全频段调谐（2.4 MS/s，每个频点 1.5 秒）")
    guard !RtlSdrDevice.enumerate().isEmpty else {
        check(false, "未发现 RTL-SDR 设备")
        return
    }
    let engine = RadioEngine()
    let probe = AudioProbe()
    engine.audioHandler = { probe.add($0) }

    struct Point { let name: String; let mhz: Double; let mode: DemodMode; let bw: Double; let gain: Int }
    let points: [Point] = [
        Point(name: "中波 MW", mhz: 0.639, mode: .am, bw: 9_000, gain: 400),
        Point(name: "短波 31m", mhz: 9.5, mode: .am, bw: 8_000, gain: 400),
        Point(name: "BPM 10 MHz", mhz: 10.0, mode: .am, bw: 6_000, gain: 400),
        Point(name: "业余 20m", mhz: 14.2, mode: .usb, bw: 2_700, gain: 400),
        Point(name: "业余 40m CW", mhz: 7.02, mode: .cw, bw: 500, gain: 400),
        Point(name: "CB 27 MHz", mhz: 27.185, mode: .am, bw: 8_000, gain: 400),
        Point(name: "调频 FM", mhz: 98.2, mode: .wfm, bw: 200_000, gain: 297),
        Point(name: "民航 121.5", mhz: 121.5, mode: .am, bw: 8_000, gain: 445),
        Point(name: "气象卫星 137.9", mhz: 137.9, mode: .wfm, bw: 140_000, gain: 445),
        Point(name: "业余 2m APRS", mhz: 144.64, mode: .nfm, bw: 12_500, gain: 445),
        Point(name: "海事 CH16", mhz: 156.8, mode: .nfm, bw: 16_000, gain: 445),
        Point(name: "公众对讲 409.75", mhz: 409.75, mode: .nfm, bw: 12_500, gain: 445),
        Point(name: "ISM 433.92", mhz: 433.92, mode: .am, bw: 20_000, gain: 445),
        Point(name: "业余 70cm", mhz: 438.5, mode: .nfm, bw: 12_500, gain: 445),
        Point(name: "电信基站 869.5", mhz: 869.5, mode: .nfm, bw: 25_000, gain: 386),
        Point(name: "ADS-B 1090", mhz: 1090, mode: .am, bw: 20_000, gain: 496),
        Point(name: "Inmarsat 1541.45", mhz: 1541.45, mode: .usb, bw: 3_000, gain: 496),
        Point(name: "铱星 1626.27", mhz: 1626.27, mode: .usb, bw: 3_000, gain: 496),
        Point(name: "频率上限 1766", mhz: 1765.9, mode: .nfm, bw: 12_500, gain: 496),
    ]

    var settings = DeviceSettings()
    settings.sampleRate = 2_400_000
    settings.centerFrequency = 98.5e6
    settings.gainTenthsDb = 297
    do {
        try engine.start(deviceIndex: 0, settings: settings, config: RadioConfig())
    } catch {
        check(false, "启动失败：\(error.localizedDescription)")
        return
    }

    print("    频点                 中心偏置   电平(dBFS)  底噪/峰值(dBFS)   音频 样本/秒  DSP   ADC 削波")
    var tuneFailures = 0
    var rateFailures = 0
    var clipFailures = 0
    for p in points {
        let tuned = p.mhz * 1e6
        let center = TuningPlanner.center(for: tuned, sampleRate: 2_400_000, mode: p.mode, bandwidth: p.bw)
        engine.setCenterFrequency(center)
        engine.setGain(tenthsDb: p.gain)
        engine.updateConfig {
            $0.mode = p.mode
            $0.bandwidth = p.bw
            $0.centerFrequency = center
            $0.offset = tuned - center
            $0.squelchDb = nil
        }
        Thread.sleep(forTimeInterval: 0.4)
        probe.reset()
        Thread.sleep(forTimeInterval: 1.5)
        let audio = probe.read()
        let stats = engine.stats
        let rate = Double(audio.frames) / 1.5
        var floorText = "—"
        if let frame = engine.spectrumStore.latestFrame(), abs(frame.centerFrequency - center) < 1 {
            let sorted = frame.db.sorted()
            floorText = String(format: "%6.1f / %6.1f", sorted[sorted.count / 10], sorted.last!)
        } else {
            tuneFailures += 1
        }
        let rateOK = abs(rate - 48_000) < 3_000
        if !rateOK { rateFailures += 1 }
        let name = p.name.padding(toLength: 16, withPad: "　", startingAt: 0)
        if stats.clipping > 0.001 { clipFailures += 1 }
        print(String(format: "    %@ %+5.0f kHz  %7.1f     %@      %6.0f %@   %4.1f%%  %.3f%%",
                     name, (tuned - center) / 1e3, stats.levelDb, floorText, rate, rateOK ? "✓" : "✗",
                     stats.dspLoad * 100, stats.clipping * 100))
    }
    check(tuneFailures == 0, "所有频点都产生了对应中心频率的频谱帧（\(points.count - tuneFailures)/\(points.count)）")
    check(rateFailures == 0, "所有模式音频输出均为 48 kHz（\(points.count - rateFailures)/\(points.count)）")
    check(clipFailures == 0, "所有频点 ADC 无过载（削波 < 0.1%）")
    check(engine.droppedBlockCount == 0, "全程丢包 \(engine.droppedBlockCount)")

    // MARK: Recording
    print("\n▶ 真机：IQ 与音频录制（3 秒）")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sdr-selftest", isDirectory: true)
    try? FileManager.default.removeItem(at: folder)
    let iqURL = folder.appendingPathComponent("test.cu8")
    let wavURL = folder.appendingPathComponent("test.wav")
    engine.setCenterFrequency(98.5e6)
    engine.setGain(tenthsDb: 297)
    engine.updateConfig { $0.mode = .wfm; $0.bandwidth = 200_000; $0.centerFrequency = 98.5e6; $0.offset = -300_000 }
    do {
        let writer = try WAVWriter(url: wavURL, sampleRate: 48_000, channels: 2)
        engine.audioHandler = { writer.write(interleaved: $0) }
        try engine.startIQRecording(to: iqURL)
        Thread.sleep(forTimeInterval: 3)
        engine.stopIQRecording()
        engine.audioHandler = nil
        writer.close()
        let iqSize = (try? FileManager.default.attributesOfItem(atPath: iqURL.path)[.size] as? Int) ?? 0
        let expected = 3 * 2_400_000 * 2
        check(abs(Double(iqSize) / Double(expected) - 1) < 0.1,
              String(format: "IQ 文件 %.1f MB（期望约 %.1f MB）", Double(iqSize) / 1e6, Double(expected) / 1e6))
        let wavSize = (try? FileManager.default.attributesOfItem(atPath: wavURL.path)[.size] as? Int) ?? 0
        let wavSeconds = Double(wavSize - 44) / (48_000 * 4)
        check(abs(wavSeconds - 3) < 0.4, String(format: "WAV 时长 %.2f 秒", wavSeconds))
        let info = Process()
        info.executableURL = URL(fileURLWithPath: "/usr/bin/afinfo")
        info.arguments = [wavURL.path]
        let pipe = Pipe()
        info.standardOutput = pipe
        try info.run()
        info.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let format = text.split(separator: "\n").first { $0.contains("Data format") }
            .map { $0.replacingOccurrences(of: "Data format:", with: "").split(separator: " ").joined(separator: " ") } ?? ""
        check(info.terminationStatus == 0 && format.contains("2 ch, 48000 Hz, Int16"), "afinfo 识别 WAV：\(format)")
    } catch {
        check(false, "录制失败：\(error.localizedDescription)")
    }
    engine.stop()

    // MARK: Sample rates
    print("\n▶ 真机：各采样率（每档 2 秒，98.2 MHz WFM 立体声）")
    for rate in RadioPipeline.supportedSampleRates {
        let rateProbe = AudioProbe()
        engine.audioHandler = { rateProbe.add($0) }
        var s = DeviceSettings()
        s.sampleRate = rate
        s.centerFrequency = 98.5e6
        s.gainTenthsDb = 297
        var c = RadioConfig()
        c.mode = .wfm
        c.bandwidth = rate >= 1_440_000 ? 200_000 : 180_000
        c.centerFrequency = s.centerFrequency
        c.offset = -300_000
        do {
            try engine.start(deviceIndex: 0, settings: s, config: c)
            Thread.sleep(forTimeInterval: 0.5)
            rateProbe.reset()
            Thread.sleep(forTimeInterval: 2)
            let audio = rateProbe.read()
            let stats = engine.stats
            let dropped = engine.droppedBlockCount
            engine.stop()
            let ok = abs(Double(audio.frames) / 2 - 48_000) < 3_000 && dropped == 0 && audio.peak > 0.05 && audio.peak <= 1
            check(ok, String(format: "%.2f MS/s：音频 %.0f 样本/秒，峰值 %.2f，立体声 %@，DSP %.1f%%，丢包 %d",
                             rate / 1e6, Double(audio.frames) / 2, audio.peak, stats.stereoLocked ? "锁定" : "未锁定",
                             stats.dspLoad * 100, dropped))
        } catch {
            check(false, "\(rate / 1e6) MS/s 启动失败：\(error.localizedDescription)")
        }
    }

    // MARK: Restart robustness
    print("\n▶ 真机：连续启停 5 次")
    var restartOK = 0
    for _ in 0..<5 {
        do {
            try engine.start(deviceIndex: 0, settings: settings, config: RadioConfig())
            Thread.sleep(forTimeInterval: 0.3)
            if engine.isRunning { restartOK += 1 }
            engine.stop()
        } catch {
            print("    启动失败：\(error.localizedDescription)")
        }
    }
    check(restartOK == 5, "启停成功 \(restartOK)/5")
}
