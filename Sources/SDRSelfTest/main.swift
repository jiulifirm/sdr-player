import Foundation
import SDRCore

// DSP self-test: synthesises I/Q signals, runs them through the real pipeline and checks the audio.
// Run with: swift run -c release sdr-selftest

var failures = 0

func check(_ condition: Bool, _ message: String) {
    print(condition ? "  ✅ \(message)" : "  ❌ \(message)")
    if !condition { failures += 1 }
}

func goertzelPower(_ x: ArraySlice<Float>, frequency: Double, sampleRate: Double) -> Double {
    let w = 2 * Double.pi * frequency / sampleRate
    let coeff = 2 * cos(w)
    var s1 = 0.0, s2 = 0.0
    for v in x {
        let s0 = Double(v) + coeff * s1 - s2
        s2 = s1
        s1 = s0
    }
    return (s1 * s1 + s2 * s2 - coeff * s1 * s2) / Double(x.count * x.count)
}

func dominantFrequency(_ x: [Float], sampleRate: Double) -> Double {
    let slice = x[x.count / 3 ..< x.count]
    var best = 0.0, bestPower = -1.0
    for f in stride(from: 200.0, through: 5_000.0, by: 25.0) {
        let p = goertzelPower(slice, frequency: f, sampleRate: sampleRate)
        if p > bestPower { bestPower = p; best = f }
    }
    return best
}

struct Run {
    var left: [Float] = []
    var right: [Float] = []
    var stats = RadioStats()
    var spectrum: SpectrumStore.Frame?
}

/// Generates `seconds` of complex baseband with `generator(t) -> (re, im)` and runs it through the pipeline.
func run(config: RadioConfig, sampleRate: Double = 2_400_000, seconds: Double = 1.0,
         generator: (Double) -> (Float, Float)) -> Run {
    let store = SpectrumStore()
    let pipeline = RadioPipeline(sampleRate: sampleRate, config: config, spectrumStore: store)
    var result = Run()
    pipeline.audioHandler = { stereo in
        for i in stride(from: 0, to: stereo.count, by: 2) {
            result.left.append(stereo[i])
            result.right.append(stereo[i + 1])
        }
    }
    var rng = SystemRandomNumberGenerator()
    let total = Int(seconds * sampleRate)
    let block = 32_768
    var produced = 0
    while produced < total {
        let n = min(block, total - produced)
        var re = [Float](repeating: 0, count: n)
        var im = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(produced + i) / sampleRate
            let (a, b) = generator(t)
            re[i] = a + Float.random(in: -0.01...0.01, using: &rng)
            im[i] = b + Float.random(in: -0.01...0.01, using: &rng)
        }
        pipeline.process(re: re, im: im)
        produced += n
    }
    result.stats = pipeline.stats
    result.spectrum = store.latestFrame()
    return result
}

func power(_ x: [Float]) -> Double {
    let s = x[x.count / 3 ..< x.count]
    return s.reduce(0.0) { $0 + Double($1 * $1) } / Double(s.count)
}

let start = Date()

print("▶ FIR 设计")
do {
    let taps = FIRDesign.lowpass(sampleRate: 48_000, passEdge: 4_000, stopEdge: 6_000)
    func response(_ f: Double) -> Double {
        var re = 0.0, im = 0.0
        for (n, h) in taps.enumerated() {
            re += Double(h) * cos(2 * .pi * f / 48_000 * Double(n))
            im -= Double(h) * sin(2 * .pi * f / 48_000 * Double(n))
        }
        return 20 * log10(sqrt(re * re + im * im))
    }
    check(abs(response(0)) < 0.05, "直流增益 ≈ 0 dB（\(String(format: "%.3f", response(0))) dB）")
    check(response(3_000) > -1, "通带 3 kHz 衰减 < 1 dB（\(String(format: "%.2f", response(3_000))) dB）")
    check(response(8_000) < -55, "阻带 8 kHz 衰减 > 55 dB（\(String(format: "%.1f", response(8_000))) dB）")
}

print("▶ 频率输入解析")
check(FrequencyFormat.parse("98.2M") == 98_200_000, "\"98.2M\" → 98.2 MHz")
check(FrequencyFormat.parse("7074k") == 7_074_000, "\"7074k\" → 7.074 MHz")
check(FrequencyFormat.parse("145.8") == 145_800_000, "\"145.8\" → 145.8 MHz")
check(FrequencyFormat.parse("1.09g") == 1_090_000_000, "\"1.09g\" → 1090 MHz")

print("▶ NFM：+200 kHz 偏置载波，1 kHz 调制音，频偏 2.5 kHz")
do {
    var config = RadioConfig()
    config.mode = .nfm
    config.bandwidth = 12_500
    config.offset = 200_000
    let r = run(config: config) { t in
        let phase = 2 * Double.pi * 200_000 * t + (2_500 / 1_000) * sin(2 * Double.pi * 1_000 * t)
        return (Float(0.4 * cos(phase)), Float(0.4 * sin(phase)))
    }
    let f = dominantFrequency(r.left, sampleRate: 48_000)
    check(abs(f - 1_000) <= 25, "解调音频主频 \(Int(f)) Hz")
    check(abs(Double(r.left.count) - 48_000) < 2_000, "音频输出 48 kHz（1 秒得到 \(r.left.count) 个样本）")
    check(r.stats.levelDb > -15, "信道电平 \(String(format: "%.1f", r.stats.levelDb)) dBFS")
}

print("▶ NFM 邻道抑制：信号偏离 25 kHz 时信道电平应显著下降")
do {
    var config = RadioConfig()
    config.mode = .nfm
    config.bandwidth = 12_500
    config.offset = 225_000
    let r = run(config: config, seconds: 0.5) { t in
        let phase = 2 * Double.pi * 200_000 * t
        return (Float(0.4 * cos(phase)), Float(0.4 * sin(phase)))
    }
    check(r.stats.levelDb < -30, "邻道电平 \(String(format: "%.1f", r.stats.levelDb)) dBFS")
}

print("▶ 立体声解码器：直接输入 240 kHz MPX")
do {
    let fs = 240_000.0
    let decoder = StereoDecoder(sampleRate: fs)
    var sum: [Float] = []
    var diff: [Float] = []
    var t0 = 0
    for blockIndex in 0..<30 {
        var mpx = [Float](repeating: 0, count: 4_800)
        for i in 0..<mpx.count {
            let t = Double(t0 + i) / fs
            let left = sin(2 * Double.pi * 1_000 * t)
            let pilot = 2 * Double.pi * 19_000 * t
            mpx[i] = Float(0.45 * left + 0.1 * sin(pilot) + 0.45 * left * sin(2 * pilot))
        }
        t0 += mpx.count
        decoder.process(mpx: mpx, sum: &sum, diff: &diff)
        if blockIndex % 10 == 9 {
            print(String(format: "    t=%.2fs 导频电平=%.3f 锁定=%@", Double(t0) / fs, decoder.pilotLevel, decoder.isLocked ? "是" : "否"))
        }
    }
    check(decoder.isLocked, "导频 PLL 锁定")
    let d = diff[diff.count / 2 ..< diff.count]
    let s = sum[sum.count / 2 ..< sum.count]
    let corr = zip(d, s).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
    check(corr > 0, "L−R 与 L+R 同相（左声道信号）")
}

print("▶ WFM 立体声：左声道 1 kHz、右声道静音，19 kHz 导频")
do {
    var config = RadioConfig()
    config.mode = .wfm
    config.bandwidth = 200_000
    config.offset = -300_000
    config.stereo = true
    let fs = 2_400_000.0
    var phase = 0.0
    let r = run(config: config, sampleRate: fs, seconds: 1.5) { t in
        let left = sin(2 * Double.pi * 1_000 * t)
        let right = 0.0
        let pilot = 2 * Double.pi * 19_000 * t
        let mpx = 0.45 * (left + right) + 0.1 * sin(pilot) + 0.45 * (left - right) * sin(2 * pilot)
        phase += 2 * Double.pi * (-300_000 + 75_000 * mpx) / fs
        return (Float(0.5 * cos(phase)), Float(0.5 * sin(phase)))
    }
    check(r.stats.stereoLocked, "导频锁定（立体声指示）")
    let separation = 10 * log10(power(r.left) / max(power(r.right), 1e-12))
    check(separation > 20, "声道分离度 \(String(format: "%.1f", separation)) dB")
    let f = dominantFrequency(r.left, sampleRate: 48_000)
    check(abs(f - 1_000) <= 25, "左声道主频 \(Int(f)) Hz")
}

print("▶ AM：-150 kHz 载波，1 kHz 50% 调制")
do {
    var config = RadioConfig()
    config.mode = .am
    config.bandwidth = 9_000
    config.offset = -150_000
    let r = run(config: config) { t in
        let env = 0.3 * (1 + 0.5 * sin(2 * Double.pi * 1_000 * t))
        let phase = 2 * Double.pi * -150_000 * t
        return (Float(env * cos(phase)), Float(env * sin(phase)))
    }
    let f = dominantFrequency(r.left, sampleRate: 48_000)
    check(abs(f - 1_000) <= 25, "解调音频主频 \(Int(f)) Hz")
}

print("▶ SSB：调谐点上方 1.2 kHz 的单音")
do {
    var usb = RadioConfig()
    usb.mode = .usb
    usb.bandwidth = 2_700
    usb.offset = 100_000
    let tone: (Double) -> (Float, Float) = { t in
        let phase = 2 * Double.pi * (100_000 + 1_200) * t
        return (Float(0.2 * cos(phase)), Float(0.2 * sin(phase)))
    }
    let u = run(config: usb, seconds: 0.8, generator: tone)
    let f = dominantFrequency(u.left, sampleRate: 48_000)
    check(abs(f - 1_200) <= 25, "USB 解调音频 \(Int(f)) Hz")
    var lsb = usb
    lsb.mode = .lsb
    let l = run(config: lsb, seconds: 0.8, generator: tone)
    let rejection = u.stats.levelDb - l.stats.levelDb
    check(rejection > 40, "LSB 对上边带信号的抑制 \(String(format: "%.1f", rejection)) dB")
}

print("▶ CW：载波上方 0 Hz 处单音应输出 700 Hz 拍频")
do {
    var config = RadioConfig()
    config.mode = .cw
    config.bandwidth = 500
    config.offset = 50_000
    let r = run(config: config, seconds: 0.8) { t in
        let phase = 2 * Double.pi * 50_000 * t
        return (Float(0.2 * cos(phase)), Float(0.2 * sin(phase)))
    }
    let f = dominantFrequency(r.left, sampleRate: 48_000)
    check(abs(f - 700) <= 25, "CW 拍频 \(Int(f)) Hz")
}

print("▶ 频谱：+500 kHz 单音")
do {
    var config = RadioConfig()
    config.fftSize = 4096
    config.mode = .nfm
    let r = run(config: config, seconds: 0.3) { t in
        let phase = 2 * Double.pi * 500_000 * t
        return (Float(0.3 * cos(phase)), Float(0.3 * sin(phase)))
    }
    if let frame = r.spectrum {
        let peak = frame.db.indices.max { frame.db[$0] < frame.db[$1] }!
        let expected = Int((500_000 / 2_400_000 + 0.5) * 4096)
        check(abs(peak - expected) <= 1, "峰值位于第 \(peak) 个频点（期望 \(expected)）")
        let level = frame.db[peak]
        check(abs(level - 20 * log10f(0.3)) < 1.5, "峰值电平 \(String(format: "%.1f", level)) dBFS（期望 ≈ -10.5）")
    } else {
        check(false, "没有生成频谱帧")
    }
}

print("▶ 智能信噪比静噪与温和型 AGC")
do {
    var emptyNFM = RadioConfig()
    emptyNFM.mode = .nfm
    emptyNFM.bandwidth = 12_500
    emptyNFM.offset = 200_000
    emptyNFM.squelchSNR = 7
    let idle = run(config: emptyNFM, seconds: 0.6) { _ in (0, 0) }
    check(abs(idle.stats.snrDb) < 2.5, String(format: "纯底噪估计 SNR ≈ 0 dB（实测 %.1f dB）", idle.stats.snrDb))
    check(!idle.stats.squelchOpen, "空载频道自动静噪静音")

    let active = run(config: emptyNFM, seconds: 0.6) { t in
        let phase = 2 * Double.pi * 200_000 * t + 2.0 * sin(2 * Double.pi * 1_000 * t)
        return (Float(0.2 * cos(phase)), Float(0.2 * sin(phase)))
    }
    check(active.stats.snrDb > 25 && active.stats.squelchOpen,
          String(format: "有信号时自动开锁（SNR +%.1f dB）", active.stats.snrDb))

    var emptyAM = RadioConfig()
    emptyAM.mode = .am
    emptyAM.bandwidth = 9_000
    emptyAM.offset = -150_000
    emptyAM.squelchSNR = nil // squelch off: test raw AGC noise floor comfort
    let amIdle = run(config: emptyAM, seconds: 0.8) { _ in (0, 0) }
    let idleRms = sqrt(power(amIdle.left))
    check(idleRms < 0.06, String(format: "AM 空频道温和 AGC 底噪 RMS %.3f（< 0.06，不炸耳）", idleRms))
}

print("▶ SSTV 慢扫描图像编解码（VIS 自动识别 + 彩条像素还原）")
for testMode in [SSTVMode.pd120, .martinM1, .robot36] {
    let decoder = SSTVDecoder()
    var detectedMode: SSTVMode?
    var latestFrame: SSTVFrame?
    decoder.onHeaderDetected = { detectedMode = $0 }
    decoder.onProgress = { latestFrame = $0 }

    let audio = SSTVTestSignal.synthesize(mode: testMode, sampleRate: 48_000, maxFrames: 6)
    let chunk = 4_096
    var i = 0
    while i < audio.count {
        decoder.feed(mono: Array(audio[i..<min(audio.count, i + chunk)]))
        i += chunk
    }
    // Flush trailing frame margin with 25 ms silence
    decoder.feed(mono: [Float](repeating: 0, count: 1_200))

    check(detectedMode == testMode, "\(testMode.rawValue)：VIS 同步头自动识别（期望 \(testMode.visCode)）")
    if let frame = latestFrame, frame.completedLines >= 4 {
        let w = frame.width
        let row = 2
        func rgbAt(barIndex: Int) -> (Int, Int, Int) {
            let x = (barIndex * w + w / 2) / 8
            let o = (row * w + x) * 4
            return (Int(frame.rgba[o]), Int(frame.rgba[o + 1]), Int(frame.rgba[o + 2]))
        }
        let white = rgbAt(barIndex: 0)
        let green = rgbAt(barIndex: 3)
        let red   = rgbAt(barIndex: 5)
        let blue  = rgbAt(barIndex: 6)
        let ok = white.0 > 190 && white.1 > 190 && white.2 > 190
            && green.1 > 170 && green.0 < 100
            && red.0 > 170 && red.1 < 100
            && blue.2 > 170 && blue.0 < 100
        check(ok, "\(testMode.rawValue)：彩条像素还原正确（白\(white) 绿\(green) 红\(red) 蓝\(blue)）")
    } else {
        check(false, "\(testMode.rawValue)：未解出足够图像行")
    }
}

print("▶ SGP4 卫星过境预报与多普勒频移")
do {
    let station = GroundStation.presets[0] // 北京
    let catalog = SatellitePropagator.defaultCatalog
    let now = Date()
    if let iss = catalog.first, let obs = SatellitePropagator.observe(iss, from: station, at: now) {
        check(abs(obs.latitudeDeg) <= 53.0, String(format: "ISS 星下点纬度 %.1f°（倾角 ≤ 51.6°）", obs.latitudeDeg))
        check(obs.rangeKm > 350 && obs.rangeKm < 14_000, String(format: "ISS 斜距 %.0f km", obs.rangeKm))
    } else {
        check(false, "ISS 轨道外推失败")
    }
    let passes = SatellitePropagator.predictPasses(for: catalog, station: station, from: now, hours: 24, minElevationDeg: 15)
    check(passes.count >= 4, "未来 24 小时预报出 \(passes.count) 次 ≥15° 过境")
    if let p = passes.first,
       let aosObs = SatellitePropagator.observe(p.satellite, from: station, at: p.startTime),
       let losObs = SatellitePropagator.observe(p.satellite, from: station, at: p.endTime) {
        let fAOS = aosObs.dopplerOffsetHz(nominalHz: p.satellite.downlinkHz)
        let fLOS = losObs.dopplerOffsetHz(nominalHz: p.satellite.downlinkHz)
        check(fAOS > 800 && fLOS < -800,
              String(format: "%@ 过境多普勒：入境 %+.0f Hz → 出境 %+.0f Hz", p.satellite.name, fAOS, fLOS))
        let skyArc = SatellitePropagator.passSkyTrack(pass: p, station: station, steps: 20)
        check(skyArc.count == 21, "天空雷达过境轨迹采样 \(skyArc.count) 点")
    }
    if let iss = catalog.first, let el = SatellitePropagator.orbitalParameters(for: iss) {
        check(abs(el.inclinationDeg - 51.64) < 0.2 && el.periodMinutes > 90 && el.periodMinutes < 96,
              String(format: "ISS 轨道六根数：倾角 %.2f°，周期 %.1f 分钟，高度 %.0f×%.0f km",
                     el.inclinationDeg, el.periodMinutes, el.perigeeAltitudeKm, el.apogeeAltitudeKm))
        let track = SatellitePropagator.orbitTrack(for: iss, around: now, samples: 48)
        let fp = SatellitePropagator.footprintCircle(latitudeDeg: 30, longitudeDeg: 116, altitudeKm: 420, segments: 32)
        check(track.count == 48 && fp.count == 33, "3D 地球仪轨道采样 \(track.count) 点，覆盖圈 \(fp.count) 点")
        let sun = SatellitePropagator.subsolarPoint(at: now)
        check(abs(sun.latitudeDeg) <= 23.5 && abs(sun.longitudeDeg) <= 180,
              String(format: "实时太阳直射点（晨昏线基准）：纬度 %+.1f°，经度 %+.1f°", sun.latitudeDeg, sun.longitudeDeg))
    }
}

print(String(format: "\n用时 %.1f 秒", Date().timeIntervalSince(start)))

// Optional hardware check: `sdr-selftest --device [MHz]` receives a real FM station for 4 seconds.
if let flag = CommandLine.arguments.firstIndex(of: "--device") {
    let mhz = CommandLine.arguments.count > flag + 1 ? Double(CommandLine.arguments[flag + 1]) ?? 98.2 : 98.2
    print("\n▶ 真机测试：RTL-SDR 接收 \(mhz) MHz WFM（4 秒）")
    let devices = RtlSdrDevice.enumerate()
    check(!devices.isEmpty, "发现设备：\(devices.first?.displayName ?? "无")")
    if !devices.isEmpty {
        let engine = RadioEngine()
        let lock = NSLock()
        var samples = 0
        var peak: Float = 0
        engine.audioHandler = { stereo in
            lock.lock()
            samples += stereo.count / 2
            for v in stereo { peak = max(peak, abs(v)) }
            lock.unlock()
        }
        var settings = DeviceSettings()
        settings.sampleRate = 2_400_000
        settings.centerFrequency = mhz * 1e6 + 300_000
        settings.gainTenthsDb = 297
        var config = RadioConfig()
        config.mode = .wfm
        config.bandwidth = 200_000
        config.offset = -300_000
        config.centerFrequency = settings.centerFrequency
        do {
            try engine.start(deviceIndex: 0, settings: settings, config: config)
            print("    调谐器：\(engine.tunerName)，增益档位 \(engine.tunerGains.count) 个")
            Thread.sleep(forTimeInterval: 4)
            let stats = engine.stats
            let frame = engine.spectrumStore.latestFrame()
            engine.stop()
            lock.lock()
            let got = samples
            let audioPeak = peak
            lock.unlock()
            check(abs(Double(got) / 4 - 48_000) < 4_000, "音频速率 \(got / 4) 样本/秒")
            check(audioPeak > 0.05, String(format: "音频峰值 %.2f", audioPeak))
            check(stats.levelDb > -40, String(format: "信道电平 %.1f dBFS", stats.levelDb))
            print(String(format: "    立体声：%@，DSP 占用 %.1f%%，丢包 %d", stats.stereoLocked ? "已锁定" : "未锁定",
                         stats.dspLoad * 100, engine.droppedBlockCount))
            check(stats.dspLoad < 0.5, "DSP 实时性（占用 < 50%）")
            if let frame {
                let sorted = frame.db.sorted()
                print(String(format: "    频谱：底噪 %.1f dBFS，峰值 %.1f dBFS（%d 点）", sorted[sorted.count / 10], sorted.last!, frame.db.count))
            }
        } catch {
            check(false, "启动失败：\(error.localizedDescription)")
        }
    }
}

if CommandLine.arguments.contains("--hardware") {
    hardwareSuite()
}

if failures == 0 {
    print("全部通过 ✅")
} else {
    print("\(failures) 项失败 ❌")
    exit(1)
}
