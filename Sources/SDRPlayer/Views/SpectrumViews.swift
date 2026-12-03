import AppKit
import SDRCore
import SwiftUI

/// Spectrum (top) + frequency axis + waterfall (bottom), with shared mouse interaction.
struct SpectrumWaterfallView: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        GeometryReader { geo in
            let spectrumHeight = max(140, geo.size.height * 0.36)
            ZStack {
                VStack(spacing: 0) {
                    SignalHintBar()
                    SpectrumView()
                        .frame(height: spectrumHeight)
                    FrequencyAxis()
                        .frame(height: 22)
                    WaterfallView(store: radio.engine.spectrumStore, params: waterfallParams)
                        .overlay(PassbandOverlay())
                }
                InteractionOverlay(
                    onTune: { fraction, snap in radio.tune(to: frequency(at: fraction), snap: snap) },
                    onScrollTune: { radio.nudge($0) },
                    onZoom: { factor, fraction in
                        radio.setZoom(radio.zoom * factor, anchor: frequency(at: fraction))
                    },
                    onPan: { radio.pan(byFraction: $0) },
                    onHover: { fraction in
                        radio.hoverFrequency = fraction.map { frequency(at: $0) }
                    }
                )
                if !radio.isRunning {
                    IdleHint()
                }
            }
        }
        .background(Color.black)
    }

    private func frequency(at fraction: Double) -> Double {
        let range = radio.visibleRange
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }

    private var waterfallParams: WaterfallParams {
        let range = radio.visibleRange
        let fullLow = radio.centerFrequency - radio.sampleRate / 2
        return WaterfallParams(
            binStart: Float((range.lowerBound - fullLow) / radio.sampleRate),
            binEnd: Float((range.upperBound - fullLow) / radio.sampleRate),
            minDb: Float(radio.minDb),
            maxDb: Float(radio.maxDb),
            palette: radio.palette
        )
    }
}

private struct IdleHint: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 42))
                .foregroundStyle(Theme.accent)
            Text(radio.devices.isEmpty ? "未检测到 RTL-SDR 设备" : "点击 ▶ 开始接收")
                .font(.title3)
            if let device = radio.devices.first {
                Text(device.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel.opacity(0.92)))
        .allowsHitTesting(false)
    }
}

struct SpectrumView: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !radio.isRunning)) { _ in
            Canvas { context, size in
                draw(context: &context, size: size)
            }
        }
        .background(Theme.display)
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let range = radio.visibleRange
        let span = range.upperBound - range.lowerBound
        let minDb = radio.minDb
        let maxDb = max(radio.maxDb, minDb + 1)
        func x(_ f: Double) -> CGFloat { CGFloat((f - range.lowerBound) / span) * size.width }
        func y(_ db: Double) -> CGFloat { CGFloat(1 - (db - minDb) / (maxDb - minDb)) * size.height }

        // Band plan strip.
        for group in BandPlan.groups {
            let color = Theme.color(for: group.category)
            for band in group.bands where band.high > range.lowerBound && band.low < range.upperBound {
                let x0 = max(0, x(band.low)), x1 = min(size.width, x(band.high))
                guard x1 - x0 > 1 else { continue }
                context.fill(Path(CGRect(x: x0, y: size.height - 4, width: x1 - x0, height: 4)), with: .color(color.opacity(0.8)))
                context.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(color.opacity(0.05)))
                if x1 - x0 > 60 {
                    context.draw(Text(band.name).font(.system(size: 10)).foregroundStyle(color),
                                 at: CGPoint(x: (x0 + x1) / 2, y: size.height - 12))
                }
            }
        }

        // dB grid.
        let firstLine = (minDb / 10).rounded(.up) * 10
        for db in stride(from: firstLine, through: maxDb, by: 10) {
            let yy = y(db)
            context.stroke(Path { p in p.move(to: CGPoint(x: 0, y: yy)); p.addLine(to: CGPoint(x: size.width, y: yy)) },
                           with: .color(Theme.grid), lineWidth: 1)
            context.draw(Text("\(Int(db))").font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary),
                         at: CGPoint(x: 18, y: yy - 7))
        }
        for tick in FrequencyAxis.ticks(for: range) {
            let xx = x(tick)
            context.stroke(Path { p in p.move(to: CGPoint(x: xx, y: 0)); p.addLine(to: CGPoint(x: xx, y: size.height)) },
                           with: .color(Theme.grid), lineWidth: 1)
        }

        // Passband + tuned frequency.
        let pb = radio.passbandRange
        let px0 = x(pb.lowerBound), px1 = x(pb.upperBound)
        context.fill(Path(CGRect(x: px0, y: 0, width: max(1, px1 - px0), height: size.height)),
                     with: .color(Theme.accent.opacity(0.14)))
        let tx = x(radio.tunedFrequency)
        context.stroke(Path { p in p.move(to: CGPoint(x: tx, y: 0)); p.addLine(to: CGPoint(x: tx, y: size.height)) },
                       with: .color(Theme.accent), lineWidth: 1)

        // Bookmarks.
        for bookmark in radio.bookmarks where range.contains(bookmark.frequency) {
            let bx = x(bookmark.frequency)
            context.fill(Path { p in
                p.move(to: CGPoint(x: bx - 4, y: 0)); p.addLine(to: CGPoint(x: bx + 4, y: 0)); p.addLine(to: CGPoint(x: bx, y: 7))
                p.closeSubpath()
            }, with: .color(.yellow))
        }

        // Spectrum trace.
        guard radio.isRunning, let frame = radio.engine.spectrumStore.latestFrame() else { return }
        let bins = frame.db.count
        let fullLow = frame.centerFrequency - frame.sampleRate / 2
        let binLow = (range.lowerBound - fullLow) / frame.sampleRate * Double(bins)
        let binsPerPixel = (span / frame.sampleRate) * Double(bins) / Double(size.width)
        let columns = Int(size.width)
        guard columns > 1 else { return }

        var line = Path()
        var fill = Path()
        fill.move(to: CGPoint(x: 0, y: size.height))
        for column in 0..<columns {
            let start = Int(binLow + Double(column) * binsPerPixel)
            let end = max(start + 1, Int(binLow + Double(column + 1) * binsPerPixel))
            var value: Float = -200
            if start < bins, end > 0 {
                for b in max(0, start)..<min(bins, end) { value = max(value, frame.db[b]) }
            }
            let point = CGPoint(x: CGFloat(column), y: min(size.height, max(0, y(Double(value)))))
            if column == 0 { line.move(to: point) } else { line.addLine(to: point) }
            fill.addLine(to: point)
        }
        fill.addLine(to: CGPoint(x: size.width, y: size.height))
        fill.closeSubpath()
        context.fill(fill, with: .linearGradient(
            Gradient(colors: [Theme.spectrumLine.opacity(0.45), Theme.spectrumLine.opacity(0.03)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        context.stroke(line, with: .color(Theme.spectrumLine), lineWidth: 1.2)

        // Cursor readout.
        if let hover = radio.hoverFrequency {
            let hx = x(hover)
            context.stroke(Path { p in p.move(to: CGPoint(x: hx, y: 0)); p.addLine(to: CGPoint(x: hx, y: size.height)) },
                           with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            let bin = Int((hover - fullLow) / frame.sampleRate * Double(bins))
            let level = (0..<bins).contains(bin) ? String(format: "  %.1f dB", frame.db[bin]) : ""
            let label = Text(FrequencyFormat.short(hover) + level)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white)
            let anchorX = hx + 8 + 150 > size.width ? hx - 160 : hx + 8
            context.draw(label, at: CGPoint(x: anchorX, y: 14), anchor: .leading)
        }
    }
}

struct FrequencyAxis: View {
    @Environment(RadioController.self) private var radio

    static func ticks(for range: ClosedRange<Double>, target: Double = 8) -> [Double] {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return [] }
        let raw = span / target
        let magnitude = pow(10, floor(log10(raw)))
        let step = [1.0, 2.0, 2.5, 5.0, 10.0].map { $0 * magnitude }.first { $0 >= raw } ?? raw
        var ticks: [Double] = []
        var f = (range.lowerBound / step).rounded(.up) * step
        while f <= range.upperBound {
            ticks.append(f)
            f += step
        }
        return ticks
    }

    var body: some View {
        Canvas { context, size in
            let range = radio.visibleRange
            let span = range.upperBound - range.lowerBound
            let ticks = Self.ticks(for: range)
            let step = ticks.count > 1 ? ticks[1] - ticks[0] : span
            let decimals = step >= 1e6 ? 0 : step >= 1e5 ? 1 : step >= 1e4 ? 2 : step >= 1e3 ? 3 : 4
            for tick in ticks {
                let x = CGFloat((tick - range.lowerBound) / span) * size.width
                context.stroke(Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: 5)) },
                               with: .color(.secondary), lineWidth: 1)
                let label = String(format: "%.\(decimals)f", tick / 1e6)
                // Skip labels that would be clipped at the edges or collide with the unit label.
                guard x > 22, x < size.width - 52 else { continue }
                context.draw(Text(label).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary),
                             at: CGPoint(x: x, y: 14))
            }
            context.draw(Text("MHz").font(.system(size: 9)).foregroundStyle(.tertiary),
                         at: CGPoint(x: size.width - 16, y: 14))
        }
        .background(Theme.panel)
    }
}

struct PassbandOverlay: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        GeometryReader { geo in
            let range = radio.visibleRange
            let span = range.upperBound - range.lowerBound
            let pb = radio.passbandRange
            let x0 = CGFloat((pb.lowerBound - range.lowerBound) / span) * geo.size.width
            let x1 = CGFloat((pb.upperBound - range.lowerBound) / span) * geo.size.width
            let tx = CGFloat((radio.tunedFrequency - range.lowerBound) / span) * geo.size.width
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: max(1, x1 - x0))
                    .offset(x: x0)
                Rectangle()
                    .fill(Theme.accent.opacity(0.7))
                    .frame(width: 1)
                    .offset(x: tx)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Mouse handling for the spectrum/waterfall area.
/// Click/drag = tune · wheel = step tune · ⌘/⌥ + wheel or pinch = zoom · horizontal swipe = pan · ←/→ = step tune.
struct InteractionOverlay: NSViewRepresentable {
    var onTune: (Double, Bool) -> Void
    var onScrollTune: (Int) -> Void
    var onZoom: (Double, Double) -> Void
    var onPan: (Double) -> Void
    var onHover: (Double?) -> Void

    func makeNSView(context: Context) -> InteractionNSView {
        let view = InteractionNSView()
        update(view)
        return view
    }

    func updateNSView(_ view: InteractionNSView, context: Context) {
        update(view)
    }

    private func update(_ view: InteractionNSView) {
        view.onTune = onTune
        view.onScrollTune = onScrollTune
        view.onZoom = onZoom
        view.onPan = onPan
        view.onHover = onHover
    }

    final class InteractionNSView: NSView {
        var onTune: ((Double, Bool) -> Void)?
        var onScrollTune: ((Int) -> Void)?
        var onZoom: ((Double, Double) -> Void)?
        var onPan: ((Double) -> Void)?
        var onHover: ((Double?) -> Void)?
        private var tracking: NSTrackingArea?
        private var scrollAccumulator: CGFloat = 0

        override var acceptsFirstResponder: Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .crosshair)
        }

        private func fraction(_ event: NSEvent) -> Double {
            let point = convert(event.locationInWindow, from: nil)
            return Double(min(max(point.x / max(bounds.width, 1), 0), 1))
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            onTune?(fraction(event), true)
        }

        override func mouseDragged(with event: NSEvent) {
            onTune?(fraction(event), true)
            onHover?(fraction(event))
        }

        override func mouseMoved(with event: NSEvent) {
            onHover?(fraction(event))
        }

        override func mouseExited(with event: NSEvent) {
            onHover?(nil)
        }

        override func scrollWheel(with event: NSEvent) {
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
                let amount = event.hasPreciseScrollingDeltas ? dy / 100 : dy / 10
                onZoom?(pow(2, Double(amount)), fraction(event))
            } else if abs(dx) > abs(dy) {
                let amount = event.hasPreciseScrollingDeltas ? dx / bounds.width : dx / 20
                onPan?(-Double(amount))
            } else {
                scrollAccumulator += event.hasPreciseScrollingDeltas ? dy / 12 : dy
                while scrollAccumulator >= 1 { onScrollTune?(1); scrollAccumulator -= 1 }
                while scrollAccumulator <= -1 { onScrollTune?(-1); scrollAccumulator += 1 }
            }
        }

        override func magnify(with event: NSEvent) {
            onZoom?(1 + Double(event.magnification), fraction(event))
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 123: onScrollTune?(-1) // ←
            case 124: onScrollTune?(1)  // →
            default: super.keyDown(with: event)
            }
        }
    }
}
