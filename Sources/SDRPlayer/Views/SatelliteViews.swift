import AppKit
import CoreGraphics
import SDRCore
import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case controls = "控制"
    case sstv = "传图"
    case satellite = "卫星"
    var id: String { rawValue }
}

/// Colour-coded pill showing whether a preset carries voice, SSTV images, digital weather imagery, or data.
struct SignalKindBadge: View {
    let kind: SignalKind

    var body: some View {
        Text(kind.badge)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.22)))
            .foregroundStyle(color)
    }

    var color: Color {
        switch kind {
        case .voice: return Color(red: 0.35, green: 0.90, blue: 0.65)
        case .sstv: return Theme.accent
        case .digitalImage: return Color(red: 0.80, green: 0.55, blue: 1.00)
        case .telemetry: return Color(red: 0.45, green: 0.80, blue: 1.00)
        }
    }
}

/// Banner displayed at the top of the spectrum when tuned to a non-voice (SSTV / digital weather / telemetry) channel.
struct SignalHintBar: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        let kind = radio.currentSignalKind
        if let hint = kind.hint {
            HStack(spacing: 8) {
                Image(systemName: kind.symbol)
                    .foregroundStyle(SignalKindBadge(kind: kind).color)
                SignalKindBadge(kind: kind)
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if kind == .sstv && (radio.inspectorTab != .sstv || !radio.showInspector) {
                    Button("打开传图面板") {
                        radio.showInspector = true
                        radio.inspectorTab = .sstv
                    }
                    .controlSize(.small)
                } else if kind == .digitalImage && radio.isRunning {
                    Button(radio.isRecordingIQ ? "停止录制 IQ" : "录制原始 IQ") {
                        radio.toggleIQRecording()
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Theme.panel.opacity(0.95))
        }
    }
}

// MARK: - SSTV Image Decoder Panel

struct SSTVPanelView: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        @Bindable var radio = radio
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Live canvas
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Theme.display)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.10)))

                    if let frame = radio.sstvFrame, let cg = Self.makeCGImage(from: frame) {
                        VStack(spacing: 6) {
                            Image(decorative: cg, scale: 1.0)
                                .interpolation(.medium)
                                .resizable()
                                .aspectRatio(CGFloat(frame.width) / CGFloat(frame.height), contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                            HStack {
                                Text(frame.mode.rawValue)
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Theme.accent)
                                Spacer()
                                Text("\(frame.completedLines) / \(frame.height) 行\(frame.isComplete ? " · 完成" : "")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(frame.isComplete ? Theme.lcd : .secondary)
                            }
                            ProgressView(value: Double(frame.completedLines), total: Double(frame.height))
                                .tint(frame.isComplete ? Theme.lcd : Theme.accent)
                        }
                        .padding(8)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "photo.badge.waveform")
                                .font(.system(size: 32))
                                .foregroundStyle(Theme.accent)
                            Text("等待 SSTV 图像信号")
                                .font(.callout.weight(.medium))
                            Text("支持 ISS 太空传图（PD120/PD180）、短波 Martin M1/M2 与 Robot 36。收到同步头后会自动识别制式并逐行出图。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        }
                        .padding(.vertical, 28)
                    }
                }
                .frame(minHeight: 220)

                Text(radio.sstvStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Demo & Save actions
                HStack(spacing: 8) {
                    Button {
                        radio.toggleSSTVDemo()
                    } label: {
                        Label(radio.isRunningSSTVDemo ? "停止演示" : "演示太空传图",
                              systemImage: radio.isRunningSSTVDemo ? "stop.fill" : "sparkles.tv")
                            .frame(maxWidth: .infinity)
                    }
                    .tint(radio.isRunningSSTVDemo ? .orange : Theme.accent)

                    Button {
                        radio.saveSSTVImage()
                    } label: {
                        Label("保存 PNG", systemImage: "square.and.arrow.down")
                    }
                    .disabled(radio.sstvFrame == nil)
                }

                if let saved = radio.lastSSTVImageURL {
                    HStack {
                        Text(saved.lastPathComponent)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([saved])
                        }
                        .controlSize(.mini)
                    }
                }

                Divider()

                // Quick frequency shortcuts & manual override
                Text("常用 SSTV 传图频点")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Button("ISS 145.800") { radio.tuneSSTVPreset(hz: 145_800_000, mode: .nfm, bw: 16_000) }
                        .controlSize(.small)
                    Button("短波 14.230") { radio.tuneSSTVPreset(hz: 14_230_000, mode: .usb, bw: 3_000) }
                        .controlSize(.small)
                    Button("2m 144.500") { radio.tuneSSTVPreset(hz: 144_500_000, mode: .nfm, bw: 15_000) }
                        .controlSize(.small)
                }

                Divider()

                Text("手动制式（错过同步头时强制解码）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("制式", selection: $radio.sstvSelectedMode) {
                    ForEach(SSTVMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                Text(radio.sstvSelectedMode.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Button("强制开始解码") { radio.forceStartSSTV() }
                    Button("清空画布") { radio.clearSSTV() }
                        .disabled(radio.sstvFrame == nil && !radio.isRunningSSTVDemo)
                }
                .controlSize(.small)
            }
            .padding(12)
        }
    }

    static func makeCGImage(from frame: SSTVFrame) -> CGImage? {
        guard frame.rgba.count == frame.width * frame.height * 4 else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(frame.rgba) as CFData) else { return nil }
        return CGImage(
            width: frame.width, height: frame.height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: frame.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

// MARK: - Satellite Pass Predictor, 3D Globe, Sky Radar & Orbital Elements Panel

enum SatelliteVisualTab: String, CaseIterable, Identifiable {
    case globe = "3D 地球仪"
    case skyRadar = "天空雷达"
    case elements = "轨道根数"
    var id: String { rawValue }
}

struct SatellitePanelView: View {
    @Environment(RadioController.self) private var radio
    @ViewState private var visualTab: SatelliteVisualTab = .globe
    @ViewState private var showAddTLE = false
    @ViewState private var customName = ""
    @ViewState private var customMHz = "145.800"
    @ViewState private var customMode: DemodMode = .nfm
    @ViewState private var customKind: SignalKind = .voice
    @ViewState private var customTLEText = ""

    var body: some View {
        @Bindable var radio = radio
        ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                // Target satellite picker at very top so all 3 visual views reflect it immediately
                Picker("目标卫星", selection: $radio.selectedSatelliteID) {
                    ForEach(radio.satellites) { sat in
                        Text(sat.name).tag(sat.noradID)
                    }
                }
                .labelsHidden()

                // 3-way visualization switcher: 3D Globe | Sky Radar | Orbital Elements
                Picker("", selection: $visualTab) {
                    ForEach(SatelliteVisualTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch visualTab {
                case .globe:
                    ZStack(alignment: .bottomLeading) {
                        GlobeView(
                            station: radio.groundStation,
                            satellites: radio.satellites,
                            selectedSatelliteID: radio.selectedSatelliteID,
                            simulatedDate: radio.simulatedGlobeDate,
                            showClouds: radio.globeShowClouds,
                            showAllSatellites: radio.globeShowAllSatellites,
                            nightLightsBoost: radio.globeNightLightsBoost,
                            focusTrigger: radio.globeFocusTrigger,
                            onSelectSatellite: { sat in radio.selectedSatelliteID = sat.noradID }
                        )
                        .frame(height: 224)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))

                        HStack(spacing: 5) {
                            Button {
                                radio.workspaceLayout = (radio.workspaceLayout == .fullEarth) ? .waterfall : .fullEarth
                            } label: {
                                Label(radio.workspaceLayout == .fullEarth ? "收起大屏" : "展开大屏",
                                      systemImage: "arrow.up.left.and.arrow.down.right")
                            }
                            .controlSize(.mini)
                            .tint(Theme.accent)

                            Spacer()

                            Button("本地") { radio.focusGlobeOnStation() }
                                .controlSize(.mini)
                            Button("追星") { radio.focusGlobeOnSatellite() }
                                .controlSize(.mini)
                        }
                        .padding(6)
                    }

                case .skyRadar:
                    SkyRadarView(
                        station: radio.groundStation,
                        satellite: radio.selectedSatellite,
                        observation: radio.currentObservation,
                        nextPass: nextPassForSelected
                    )
                    .frame(height: 224)

                case .elements:
                    OrbitalElementsCard(
                        satellite: radio.selectedSatellite,
                        showAddTLE: $showAddTLE,
                        customName: $customName,
                        customMHz: $customMHz,
                        customMode: $customMode,
                        customKind: $customKind,
                        customTLEText: $customTLEText
                    )
                }

                // Live telemetry & Doppler tracking card
                if let sat = radio.selectedSatellite {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                SignalKindBadge(kind: sat.kind)
                                Text(FrequencyFormat.short(sat.downlinkHz) + " · " + sat.mode.rawValue)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let obs = radio.currentObservation {
                                    Text(String(format: "高度 %.0f km", obs.altitudeKm))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            if let obs = radio.currentObservation {
                                let visible = obs.elevationDeg >= 0
                                Text(String(format: "仰角 %+.1f° (%@) · 方位 %.0f° (%@) · %.0f km",
                                            obs.elevationDeg, visible ? "可见" : "地平线下",
                                            obs.azimuthDeg, obs.compassDirection, obs.rangeKm))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(visible ? Theme.lcd : .secondary)

                                let doppler = obs.dopplerOffsetHz(nominalHz: sat.downlinkHz)
                                Text(String(format: "多普勒 %+.0f Hz → %.6f MHz",
                                            doppler, obs.dopplerFrequency(nominalHz: sat.downlinkHz) / 1e6))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Theme.accent)
                            }

                            HStack(spacing: 8) {
                                Button("调谐到此星") {
                                    radio.selectAndTuneSatellite(sat)
                                }
                                .controlSize(.small)

                                Toggle("自动多普勒", isOn: $radio.dopplerTracking)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                            }
                        }
                        .padding(3)
                    }
                }

                // Ground station & CelesTrak update row
                HStack(spacing: 6) {
                    Menu("观测地：\(radio.groundStation.name)") {
                        ForEach(GroundStation.presets, id: \.name) { preset in
                            Button(preset.name) { radio.setGroundStation(preset) }
                        }
                    }
                    .controlSize(.small)

                    Spacer()

                    if let status = radio.tleStatus {
                        Text(status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }

                    Button {
                        radio.refreshTLEs()
                    } label: {
                        Label(radio.isFetchingTLE ? "更新中" : "更新星历", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(radio.isFetchingTLE)
                }

                Divider()

                // Upcoming 24h passes
                HStack {
                    Text("未来 24 小时过境预报（仰角 ≥ 15°）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(radio.upcomingPasses.count) 次")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if radio.upcomingPasses.isEmpty {
                    Text("未来 24 小时内无高仰角过境")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(radio.upcomingPasses.prefix(16)) { pass in
                            PassRow(pass: pass) {
                                radio.selectAndTuneSatellite(pass.satellite)
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private var nextPassForSelected: SatellitePass? {
        guard let id = radio.selectedSatellite?.noradID else { return nil }
        return radio.upcomingPasses.first { $0.satellite.noradID == id }
    }
}

// MARK: - Polar Sky Pass Radar (Azimuth / Elevation)

private struct SkyRadarView: View {
    let station: GroundStation
    let satellite: SatelliteElement?
    let observation: SatelliteObservation?
    let nextPass: SatellitePass?

    private static let hmFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Canvas { context, size in
                let cx = size.width / 2
                let cy = size.height / 2
                let radius = min(size.width, size.height) * 0.41

                func polar(_ azDeg: Double, _ elDeg: Double) -> CGPoint {
                    let r = radius * CGFloat(max(0, 90 - elDeg) / 90.0)
                    let rad = azDeg * .pi / 180
                    return CGPoint(x: cx + r * CGFloat(sin(rad)), y: cy - r * CGFloat(cos(rad)))
                }

                // Concentric elevation rings: 0° (horizon), 30°, 60°
                for (el, alpha) in [(0.0, 0.32), (30.0, 0.16), (60.0, 0.14)] {
                    let rr = radius * CGFloat((90 - el) / 90.0)
                    let rect = CGRect(x: cx - rr, y: cy - rr, width: rr * 2, height: rr * 2)
                    context.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(alpha)), lineWidth: 1)
                }

                // N-S / E-W crosshairs
                for deg in [0.0, 45.0, 90.0, 135.0] {
                    let p1 = polar(deg, 0)
                    let p2 = polar(deg + 180, 0)
                    context.stroke(Path { p in p.move(to: p1); p.addLine(to: p2) },
                                   with: .color(.white.opacity(deg.truncatingRemainder(dividingBy: 90) == 0 ? 0.18 : 0.07)), lineWidth: 1)
                }

                // Compass labels
                for (label, az) in [("北 N", 0.0), ("东 E", 90.0), ("南 S", 180.0), ("西 W", 270.0)] {
                    let r = radius + 13
                    let rad = az * .pi / 180
                    let pt = CGPoint(x: cx + r * CGFloat(sin(rad)), y: cy - r * CGFloat(cos(rad)))
                    context.draw(Text(label).font(.system(size: 10, weight: .semibold)).foregroundStyle(az == 0 ? Theme.accent : .secondary), at: pt)
                }
                context.draw(Text("30°").font(.system(size: 8)).foregroundStyle(.tertiary), at: CGPoint(x: cx + 10, y: cy - radius * 0.67))
                context.draw(Text("60°").font(.system(size: 8)).foregroundStyle(.tertiary), at: CGPoint(x: cx + 10, y: cy - radius * 0.33))

                // Next pass trajectory arc
                if let pass = nextPass {
                    let pts = SatellitePropagator.passSkyTrack(pass: pass, station: station, steps: 36)
                    if pts.count >= 2 {
                        var path = Path()
                        path.move(to: polar(pts[0].azimuthDeg, pts[0].elevationDeg))
                        for pt in pts.dropFirst() {
                            path.addLine(to: polar(pt.azimuthDeg, pt.elevationDeg))
                        }
                        context.stroke(path, with: .color(Theme.spectrumLine), lineWidth: 2.0)

                        // AOS dot (green), Peak star, LOS dot (red)
                        let pStart = polar(pts.first!.azimuthDeg, pts.first!.elevationDeg)
                        let pEnd = polar(pts.last!.azimuthDeg, pts.last!.elevationDeg)
                        let pMax = polar(pass.maxAzimuthDeg, pass.maxElevationDeg)
                        context.fill(Path(ellipseIn: CGRect(x: pStart.x - 3.5, y: pStart.y - 3.5, width: 7, height: 7)), with: .color(.green))
                        context.fill(Path(ellipseIn: CGRect(x: pMax.x - 4, y: pMax.y - 4, width: 8, height: 8)), with: .color(.yellow))
                        context.fill(Path(ellipseIn: CGRect(x: pEnd.x - 3.5, y: pEnd.y - 3.5, width: 7, height: 7)), with: .color(.red))
                    }
                }

                // Live overhead satellite marker if above horizon
                if let obs = observation, obs.elevationDeg >= 0 {
                    let p = polar(obs.azimuthDeg, obs.elevationDeg)
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)), with: .color(Theme.accent.opacity(0.35)))
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(Theme.accent))
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.display))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))

            if let pass = nextPass {
                Text(String(format: "下次过境 %@–%@ · 最高 %.0f°（绿=升 黄=顶 红=落）",
                            Self.hmFmt.string(from: pass.startTime), Self.hmFmt.string(from: pass.endTime), pass.maxElevationDeg))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
        }
    }
}

// MARK: - Keplerian Orbital Elements & Custom TLE Importer

private struct OrbitalElementsCard: View {
    @Environment(RadioController.self) private var radio
    let satellite: SatelliteElement?
    @Binding var showAddTLE: Bool
    @Binding var customName: String
    @Binding var customMHz: String
    @Binding var customMode: DemodMode
    @Binding var customKind: SignalKind
    @Binding var customTLEText: String

    private static let epochFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sat = satellite, let el = SatellitePropagator.orbitalParameters(for: sat) {
                VStack(spacing: 4) {
                    row("NORAD 编号 / 历元", "#\(el.noradID) · \(Self.epochFmt.string(from: el.epochDate))")
                    row("轨道倾角 i / 升交点 Ω", String(format: "%.4f°  /  %.4f°", el.inclinationDeg, el.raanDeg))
                    row("偏心率 e / 近地点幅角 ω", String(format: "%.7f  /  %.4f°", el.eccentricity, el.argOfPerigeeDeg))
                    row("平近点角 M / 每日圈数 n", String(format: "%.4f°  /  %.5f rev/d", el.meanAnomalyDeg, el.meanMotionRevPerDay))
                    row("绕地周期 / 近·远地点", String(format: "%.1f 分钟  /  %.0f × %.0f km", el.periodMinutes, el.perigeeAltitudeKm, el.apogeeAltitudeKm))
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.display))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.10)))

                Text("\(sat.line1)\n\(sat.line2)")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
            }

            DisclosureGroup("＋ 导入自定义 TLE 轨道根数", isExpanded: $showAddTLE) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("名称（可选）", text: $customName)
                            .textFieldStyle(.roundedBorder)
                        TextField("下行 MHz", text: $customMHz)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 86)
                    }
                    HStack(spacing: 6) {
                        Picker("解调", selection: $customMode) {
                            ForEach(DemodMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("类型", selection: $customKind) {
                            Text("语音").tag(SignalKind.voice)
                            Text("SSTV").tag(SignalKind.sstv)
                            Text("云图").tag(SignalKind.digitalImage)
                            Text("数据").tag(SignalKind.telemetry)
                        }
                    }
                    .controlSize(.small)

                    TextEditor(text: $customTLEText)
                        .font(.system(size: 9.5, design: .monospaced))
                        .frame(height: 54)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.15)))

                    Button("解析并加入星表") {
                        let mhz = Double(customMHz.trimmingCharacters(in: .whitespaces)) ?? 145.8
                        if radio.addCustomSatellite(tleText: customTLEText, name: customName, downlinkMHz: mhz, mode: customMode, kind: customKind) {
                            customTLEText = ""
                            customName = ""
                            showAddTLE = false
                        } else {
                            radio.errorMessage = "TLE 格式有误：请粘贴包含以 \"1 \" 和 \"2 \" 开头的标准两行轨道根数。"
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .font(.caption)
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer()
            Text(v).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.lcd)
        }
    }
}

private struct PassRow: View {
    let pass: SatellitePass
    let onSelect: () -> Void

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        let highPass = pass.maxElevationDeg >= 40
        Button(action: onSelect) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(pass.satellite.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        SignalKindBadge(kind: pass.satellite.kind)
                    }
                    Text("\(dayPrefix(pass.startTime))\(Self.timeFmt.string(from: pass.startTime))–\(Self.timeFmt.string(from: pass.endTime)) · \(Int(pass.durationSeconds / 60))分")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(String(format: "%@%.0f°", highPass ? "★ " : "", pass.maxElevationDeg))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(highPass ? Theme.lcd.opacity(0.22) : Color.white.opacity(0.08)))
                    .foregroundStyle(highPass ? Theme.lcd : .secondary)
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.04)))
        }
        .buttonStyle(.plain)
        .help("点击调谐到该卫星下行频率（★ 表示 ≥40° 黄金高仰角过境，最适合室外接收）")
    }

    private func dayPrefix(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "今日 " : "明日 "
    }
}
