import SDRCore
import SwiftUI

struct StatusBar: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                Circle()
                    .fill(radio.isRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(deviceText).lineLimit(1)
            }
            item("采样率", String(format: "%.2f MS/s", radio.sampleRate / 1e6))
            item("中心", FrequencyFormat.short(radio.centerFrequency))
            item("带宽", FrequencyFormat.bandwidth(radio.bandwidth))
            if radio.isRunning {
                item("DSP", String(format: "%.0f%%", radio.dspLoad * 100))
                item("丢包", "\(radio.droppedBlocks)")
            }
            if radio.mode == .wfm && radio.isRunning {
                Text(radio.stereoLocked ? "立体声" : "单声道")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(radio.stereoLocked ? Color.red.opacity(0.8) : Color.gray.opacity(0.35)))
            }
            if radio.isRunning && radio.squelchMode != .off && !radio.squelchOpen && !radio.scanState.isActive {
                Text("静噪待机（无信号已静音）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
            }
            if let scanText = radio.scanState.statusText ?? radio.scanNotice {
                HStack(spacing: 4) {
                    if radio.scanState.isActive {
                        Circle().fill(Theme.accent).frame(width: 7, height: 7)
                    }
                    Text(scanText)
                        .foregroundStyle(radio.scanState.isActive ? Theme.accent : Theme.lcd)
                        .lineLimit(1)
                }
            }
            if radio.isOverloaded {
                Label(String(format: "过载 %.1f%%，请降低射频增益", radio.clipping * 100), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if radio.isRecordingAudio || radio.isRecordingIQ {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack(spacing: 4) {
                        Circle().fill(Color.red).frame(width: 8, height: 8)
                        Text("录制中 \(elapsed)")
                    }
                }
            }
            Spacer()
            if let band = radio.currentBand {
                Text(band.name).foregroundStyle(Theme.accent)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Theme.panel)
    }

    private var deviceText: String {
        if radio.isRunning, let device = radio.engine.deviceInfo { return device.displayName }
        if let device = radio.devices.first { return "\(device.displayName)（未启动）" }
        return "未连接设备"
    }

    private var elapsed: String {
        guard let start = radio.recordingStarted else { return "" }
        let s = Int(Date().timeIntervalSince(start))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func item(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
            Text(value).foregroundStyle(.primary).font(.system(size: 11, design: .monospaced))
        }
    }
}
