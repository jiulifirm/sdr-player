import AppKit
import SDRCore
import SwiftUI

struct TopBar: View {
    @Environment(RadioController.self) private var radio
    @ViewState private var entry = ""

    var body: some View {
        @Bindable var radio = radio
        HStack(spacing: 14) {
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

            TextField("输入频率 98.2M", text: $entry)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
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
            .frame(width: 300)

            Spacer(minLength: 8)

            SMeter(levelDb: radio.levelDb,
                   squelch: radio.squelchEnabled ? radio.squelchLevel : nil,
                   open: radio.squelchOpen)
                .frame(width: 170)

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
    let squelch: Double?
    let open: Bool

    private let low = -100.0
    private let high = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("信号")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f dBFS", levelDb))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(open ? Theme.lcd : .secondary)
            }
            GeometryReader { geo in
                let fraction = (min(max(levelDb, low), high) - low) / (high - low)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.08))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * fraction)
                        .animation(.linear(duration: 0.1), value: fraction)
                    if let squelch {
                        let x = (min(max(squelch, low), high) - low) / (high - low) * geo.size.width
                        Rectangle().fill(Color.white).frame(width: 2).offset(x: x - 1)
                    }
                }
            }
            .frame(height: 8)
        }
    }
}
