import AppKit
import SDRCore
import SwiftUI

struct TopBar: View {
    @Environment(RadioController.self) private var radio
    @ViewState private var entry = ""

    var body: some View {
        @Bindable var radio = radio
        HStack(spacing: 12) {
            Button {
                radio.toggleRunning()
            } label: {
                Image(systemName: radio.isRunning ? "stop.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(radio.isRunning ? Color.red.opacity(0.85) : Theme.accent))
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .help(radio.isRunning ? "停止 (⌘R)" : "开始 (⌘R)")

            FrequencyDisplay(frequency: radio.tunedFrequency) { radio.tune(to: $0) }

            ScanCluster()

            TextField("频率 98.2M", text: $entry)
                .textFieldStyle(.roundedBorder)
                .frame(width: 112)
                .onSubmit {
                    if let f = FrequencyFormat.parse(entry) { radio.tune(to: f) }
                    entry = ""
                }

            Picker("", selection: $radio.mode) {
                ForEach(DemodMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode).help(mode.title)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 276)

            Spacer(minLength: 6)

            SMeter(
                levelDb: radio.levelDb,
                snrDb: radio.snrDb,
                squelchThresholdDb: effectiveSquelchThreshold,
                squelchActive: radio.squelchMode != .off,
                open: radio.squelchOpen,
                isRunning: radio.isRunning,
                onToggleSquelch: {
                    radio.squelchMode = (radio.squelchMode == .off) ? .auto : .off
                }
            )
            .frame(width: 185)

            HStack(spacing: 6) {
                Button {
                    radio.muted.toggle()
                } label: {
                    Image(systemName: radio.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.plain)
                .help("静音")
                Slider(value: $radio.volume, in: 0...1)
                    .frame(width: 90)
            }

            HStack(spacing: 3) {
                ForEach(WorkspaceLayout.allCases) { layout in
                    let active = radio.workspaceLayout == layout
                    Button {
                        radio.workspaceLayout = layout
                    } label: {
                        Image(systemName: layout.symbol)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 26, height: 24)
                            .background(RoundedRectangle(cornerRadius: 5).fill(active ? Theme.accent : Color.white.opacity(0.07)))
                            .foregroundStyle(active ? .black : .primary)
                    }
                    .buttonStyle(.plain)
                    .help("主舞台视图：\(layout.rawValue)")
                }
            }

            HStack(spacing: 4) {
                Button { radio.showSidebar.toggle() } label: { Image(systemName: "sidebar.left") }
                    .help("显示/隐藏频段栏")
                Button { radio.showInspector.toggle() } label: { Image(systemName: "sidebar.right") }
                    .help("显示/隐藏设置栏")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.panel)
    }

    private var effectiveSquelchThreshold: Double? {
        switch radio.squelchMode {
        case .auto: return radio.isRunning ? radio.noiseFloorDb + radio.squelchSNR : nil
        case .manual: return radio.squelchLevel
        case .off: return nil
        }
    }
}

/// Car-stereo style seek buttons (⏮ / 巡航 / ⏭).
private struct ScanCluster: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        let patrolling: Bool = {
            if case .patrolling = radio.scanState { return true }
            if case .holding = radio.scanState { return true }
            return false
        }()
        let seekingBack = radio.scanState == .seeking(direction: -1)
        let seekingFwd = radio.scanState == .seeking(direction: 1)

        HStack(spacing: 4) {
            Button {
                seekingBack ? radio.stopScan() : radio.seekPrevious()
            } label: {
                Image(systemName: seekingBack ? "stop.fill" : "backward.end.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 5).fill(seekingBack ? Theme.accent : Color.white.opacity(0.08)))
                    .foregroundStyle(seekingBack ? .black : .primary)
            }
            .buttonStyle(.plain)
            .help("向前搜台 (⌘[)")

            Button {
                radio.toggleScanPatrol()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: patrolling ? "dot.radiowaves.left.and.right" : "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                    Text(patrolling ? "巡航中" : "搜台")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 5).fill(patrolling ? Theme.accent : Color.white.opacity(0.08)))
                .foregroundStyle(patrolling ? .black : .primary)
            }
            .buttonStyle(.plain)
            .help("在当前频段自动巡航扫描，遇到信号自动停靠守听 (⇧⌘S)")

            Button {
                seekingFwd ? radio.stopScan() : radio.seekNext()
            } label: {
                Image(systemName: seekingFwd ? "stop.fill" : "forward.end.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 5).fill(seekingFwd ? Theme.accent : Color.white.opacity(0.08)))
                    .foregroundStyle(seekingFwd ? .black : .primary)
            }
            .buttonStyle(.plain)
            .help("向后搜下一台 (⌘])")
        }
    }
}

/// Radio-style frequency readout. Hover a digit and scroll (or click its upper/lower half) to tune that digit.
struct FrequencyDisplay: View {
    let frequency: Double
    let onChange: (Double) -> Void

    var body: some View {
        let hz = Int64(frequency.rounded())
        HStack(spacing: 0) {
            ForEach((0..<10).reversed(), id: \.self) { place in
                let power = pow10(place)
                let digit = Int((hz / power) % 10)
                let leading = hz < power && place > 0
                DigitCell(digit: digit, dim: leading) { delta in
                    onChange(frequency + Double(delta) * Double(power))
                }
                if place == 9 || place == 6 || place == 3 {
                    Text(".")
                        .font(.system(size: 30, weight: .light, design: .monospaced))
                        .foregroundStyle(Theme.lcd.opacity(hz < power ? 0.25 : 0.8))
                        .frame(width: 10)
                }
            }
            Text("Hz")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
                .padding(.top, 10)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.display))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.08)))
        .help("鼠标悬停在某一位上滚动滚轮调谐，点击上半/下半部分加/减")
    }

    private func pow10(_ n: Int) -> Int64 {
        var v: Int64 = 1
        for _ in 0..<n { v *= 10 }
        return v
    }
}

private struct DigitCell: View {
    let digit: Int
    let dim: Bool
    let onStep: (Int) -> Void
    @ViewState private var hovering = false

    var body: some View {
        Text("\(digit)")
            .font(.system(size: 30, weight: .medium, design: .monospaced))
            .foregroundStyle(Theme.lcd.opacity(dim ? 0.25 : 1))
            .frame(width: 20, height: 40)
            .background(hovering ? Color.white.opacity(0.10) : Color.clear)
            .overlay(ScrollClickCatcher(onScroll: onStep, onClick: { upper in onStep(upper ? 1 : -1) }))
            .onHover { hovering = $0 }
    }
}

/// Captures scroll-wheel and click events for a SwiftUI view.
struct ScrollClickCatcher: NSViewRepresentable {
    var onScroll: (Int) -> Void
    var onClick: (Bool) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onScroll = onScroll
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onScroll = onScroll
        view.onClick = onClick
    }

    final class CatcherView: NSView {
        var onScroll: ((Int) -> Void)?
        var onClick: ((Bool) -> Void)?
        private var accumulated: CGFloat = 0

        override func scrollWheel(with event: NSEvent) {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12 : event.scrollingDeltaY
            accumulated += delta
            while accumulated >= 1 { onScroll?(1); accumulated -= 1 }
            while accumulated <= -1 { onScroll?(-1); accumulated += 1 }
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            onClick?(point.y > bounds.midY)
        }
    }
}

struct SMeter: View {
    let levelDb: Double
    let snrDb: Double
    let squelchThresholdDb: Double?
    let squelchActive: Bool
    let open: Bool
    let isRunning: Bool
    let onToggleSquelch: () -> Void

    private let low = -100.0
    private let high = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Button(action: onToggleSquelch) {
                    Text(squelchActive ? (isRunning && !open ? "静噪静音" : "静噪开") : "静噪关")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(squelchActive ? (open ? Theme.lcd.opacity(0.22) : Color.orange.opacity(0.28)) : Color.white.opacity(0.08)))
                        .foregroundStyle(squelchActive ? (open ? Theme.lcd : .orange) : .secondary)
                }
                .buttonStyle(.plain)
                .help("点击快速开关智能静噪（自动过滤空频道白噪音）")

                Spacer(minLength: 2)

                if isRunning {
                    Text(String(format: "SNR %+.0f dB", snrDb))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(open ? Theme.lcd : .secondary)
                } else {
                    Text(String(format: "%.1f dBFS", levelDb))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                let fraction = (min(max(levelDb, low), high) - low) / (high - low)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.08))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .opacity(open || !isRunning ? 1.0 : 0.35)
                        .frame(width: geo.size.width * fraction)
                        .animation(.linear(duration: 0.1), value: fraction)
                    if let squelchThresholdDb {
                        let x = (min(max(squelchThresholdDb, low), high) - low) / (high - low) * geo.size.width
                        Rectangle().fill(Color.white).frame(width: 2).offset(x: x - 1)
                    }
                }
            }
            .frame(height: 8)
        }
    }
}
