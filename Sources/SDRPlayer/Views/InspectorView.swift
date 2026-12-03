import SDRCore
import SwiftUI

struct InspectorView: View {
    @Environment(RadioController.self) private var radio
    @ViewState private var confirmBiasTee = false

    var body: some View {
        @Bindable var radio = radio
        VStack(spacing: 0) {
            Picker("", selection: $radio.inspectorTab) {
                Label("控制", systemImage: "slider.horizontal.3").tag(InspectorTab.controls)
                Label("传图", systemImage: "photo").tag(InspectorTab.sstv)
                Label("卫星", systemImage: "globe.asia.australia").tag(InspectorTab.satellite)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.panel)

            Divider()

            switch radio.inspectorTab {
            case .controls:
                controlsForm
            case .sstv:
                SSTVPanelView()
            case .satellite:
                SatellitePanelView()
            }
        }
        .alert("开启 Bias-T 供电？", isPresented: $confirmBiasTee) {
            Button("开启", role: .destructive) { radio.biasTee = true }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Bias-T 会通过天线接口输出 4.5 V 直流电，仅在连接有源天线或 LNA 时开启。普通拉杆天线不需要。")
        }
    }

    @ViewBuilder
    private var controlsForm: some View {
        @Bindable var radio = radio
        Form {
            Section("设备") {
                Picker("设备", selection: $radio.selectedDeviceIndex) {
                    if radio.devices.isEmpty { Text("未检测到").tag(0) }
                    ForEach(radio.devices) { device in
                        Text(device.displayName).tag(device.index)
                    }
                }
                .disabled(radio.isRunning)
                HStack {
                    Button("刷新设备") { radio.refreshDevices() }
                        .disabled(radio.isRunning)
                    Spacer()
                    if !radio.tunerName.isEmpty {
                        Text(radio.tunerName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker("采样率", selection: $radio.sampleRate) {
                    ForEach(RadioPipeline.supportedSampleRates, id: \.self) { rate in
                        Text(String(format: "%.2f MS/s", rate / 1e6)).tag(rate)
                    }
                }
                Toggle("自动增益 (AGC)", isOn: $radio.autoGain)
                GainSlider(gains: radio.tunerGains, value: $radio.gainTenthsDb)
                    .disabled(radio.autoGain)
                Stepper(value: $radio.ppm, in: -100...100) {
                    Text("频率校正 \(radio.ppm) ppm")
                }
                Toggle("Bias-T 供电 (4.5 V)", isOn: Binding(
                    get: { radio.biasTee },
                    set: { on in
                        if on { confirmBiasTee = true } else { radio.biasTee = false }
                    }
                ))
                .disabled(!radio.isRunning)
            }

            Section("搜台与扫描") {
                HStack(spacing: 6) {
                    Button("⏮ 上台") { radio.seekPrevious() }
                        .frame(maxWidth: .infinity)
                    Button(radio.scanState.isActive ? "■ 停止" : "频段巡航") { radio.toggleScanPatrol() }
                        .frame(maxWidth: .infinity)
                        .tint(radio.scanState.isActive ? .orange : nil)
                    Button("下台 ⏭") { radio.seekNext() }
                        .frame(maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("搜台灵敏度 (SNR)")
                        Spacer()
                        Text(String(format: "+%.0f dB", radio.scanSensitivityDb))
                            .font(.system(.body, design: .monospaced))
                    }
                    Slider(value: $radio.scanSensitivityDb, in: 5...25, step: 1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("信号消失驻留")
                        Spacer()
                        Text(String(format: "%.0f 秒", radio.scanHoldSeconds))
                            .font(.system(.body, design: .monospaced))
                    }
                    Slider(value: $radio.scanHoldSeconds, in: 1...10, step: 1)
                }
                if let text = radio.scanState.statusText ?? radio.scanNotice {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(radio.scanState.isActive ? Theme.accent : .secondary)
                }
            }

            Section("解调与静噪") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("带宽")
                        Spacer()
                        Text(FrequencyFormat.bandwidth(radio.bandwidth))
                            .font(.system(.body, design: .monospaced))
                    }
                    Slider(value: $radio.bandwidth, in: radio.mode.bandwidthRange)
                }
                Picker("调谐步进", selection: $radio.step) {
                    ForEach(stepOptions, id: \.self) { step in
                        Text(FrequencyFormat.bandwidth(step)).tag(step)
                    }
                }
                Picker("静噪模式", selection: $radio.squelchMode) {
                    ForEach(SquelchMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                if radio.squelchMode == .auto {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("信噪比门限")
                            Spacer()
                            Text(String(format: "+%.0f dB", radio.squelchSNR))
                                .font(.system(.body, design: .monospaced))
                        }
                        Slider(value: $radio.squelchSNR, in: 3...25, step: 1)
                        if radio.isRunning {
                            Text(String(format: "当前信噪比 %+.1f dB · %@", radio.snrDb, radio.squelchOpen ? "已开锁播放" : "空频道已静音"))
                                .font(.caption)
                                .foregroundStyle(radio.squelchOpen ? Theme.lcd : .secondary)
                        }
                    }
                } else if radio.squelchMode == .manual {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("固定门限")
                            Spacer()
                            Text(String(format: "%.0f dBFS", radio.squelchLevel))
                                .font(.system(.body, design: .monospaced))
                        }
                        Slider(value: $radio.squelchLevel, in: -100...0)
                    }
                }
                if radio.mode == .wfm {
                    Toggle("立体声", isOn: $radio.stereo)
                }
                if radio.mode == .nfm {
                    Toggle("滤除亚音 (CTCSS)", isOn: $radio.ctcssFilter)
                }
            }

            Section("显示") {
                Picker("FFT 点数", selection: $radio.fftSize) {
                    ForEach(RadioController.fftOptions, id: \.self) { Text("\($0)").tag($0) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("频谱平滑")
                    Slider(value: $radio.averaging, in: 0...0.95)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("dB 范围")
                        Spacer()
                        Text("\(Int(radio.minDb)) ~ \(Int(radio.maxDb))")
                            .font(.system(.body, design: .monospaced))
                    }
                    Slider(value: $radio.minDb, in: -160...(radio.maxDb - 10)) { Text("下限") }
                    Slider(value: $radio.maxDb, in: (radio.minDb + 10)...20) { Text("上限") }
                    Button("自动范围") { radio.autoRange() }
                        .disabled(!radio.isRunning)
                }
                Picker("色板", selection: $radio.palette) {
                    ForEach(Palette.allCases) { Text($0.rawValue).tag($0) }
                }
                HStack {
                    Text("缩放 ×\(String(format: radio.zoom < 10 ? "%.1f" : "%.0f", radio.zoom))")
                    Spacer()
                    Button { radio.setZoom(radio.zoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Button { radio.setZoom(radio.zoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                    Button("全景") { radio.setZoom(1) }
                }
            }

            Section("录音") {
                HStack {
                    Button {
                        radio.toggleAudioRecording()
                    } label: {
                        Label(radio.isRecordingAudio ? "停止录音" : "录制音频", systemImage: radio.isRecordingAudio ? "stop.circle.fill" : "record.circle")
                    }
                    .tint(radio.isRecordingAudio ? .red : nil)
                    Button {
                        radio.toggleIQRecording()
                    } label: {
                        Label(radio.isRecordingIQ ? "停止 IQ" : "录制 IQ", systemImage: radio.isRecordingIQ ? "stop.circle.fill" : "waveform")
                    }
                }
                .disabled(!radio.isRunning)
                if let url = radio.lastRecordingURL {
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Button("在 Finder 中显示") { radio.revealRecordings() }
            }
        }
        .formStyle(.grouped)
    }

    private var stepOptions: [Double] {
        var options = RadioController.stepOptions
        if !options.contains(radio.step) { options.append(radio.step); options.sort() }
        return options
    }
}

private struct GainSlider: View {
    let gains: [Int]
    @Binding var value: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("射频增益")
                Spacer()
                Text(String(format: "%.1f dB", Double(value) / 10))
                    .font(.system(.body, design: .monospaced))
            }
            if gains.count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(gains.firstIndex(of: value) ?? nearestIndex) },
                        set: { value = gains[Int($0.rounded())] }
                    ),
                    in: 0...Double(gains.count - 1),
                    step: 1
                )
            } else {
                Text("启动设备后可调").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var nearestIndex: Int {
        gains.indices.min { abs(gains[$0] - value) < abs(gains[$1] - value) } ?? 0
    }
}
