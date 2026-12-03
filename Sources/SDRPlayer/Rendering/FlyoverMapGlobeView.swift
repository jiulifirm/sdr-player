import AppKit
import MapKit
import SDRCore
import SwiftUI

/// Google Earth-style 3D realistic satellite globe powered by `MKMapView` with `.realistic` elevation.
/// Zooms seamlessly from outer space down to 3D mountains, cities, airport runways, and individual streets,
/// with live satellite markers, ground tracks, and radio horizon footprints overlaid.
struct FlyoverMapGlobeView: NSViewRepresentable {
    let station: GroundStation
    let satellites: [SatelliteElement]
    let selectedSatelliteID: Int
    let simulatedDate: Date
    let showLabels: Bool
    let showAllSatellites: Bool
    let focusTrigger: Int
    var onSelectSatellite: ((SatelliteElement) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = true
        map.showsZoomControls = true
        map.isPitchEnabled = true
        map.isRotateEnabled = true
        map.isZoomEnabled = true
        applyConfig(to: map)
        map.camera = MKMapCamera(
            lookingAtCenter: CLLocationCoordinate2D(latitude: station.latitude, longitude: station.longitude),
            fromDistance: 14_500_000, pitch: 0, heading: 0
        )
        updateOverlays(map: map, coordinator: context.coordinator)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelectSatellite = onSelectSatellite
        if context.coordinator.lastShowLabels != showLabels {
            context.coordinator.lastShowLabels = showLabels
            applyConfig(to: map)
        }
        updateOverlays(map: map, coordinator: context.coordinator)
    }

    private func applyConfig(to map: MKMapView) {
        if showLabels {
            let cfg = MKHybridMapConfiguration(elevationStyle: .realistic)
            map.preferredConfiguration = cfg
        } else {
            let cfg = MKImageryMapConfiguration(elevationStyle: .realistic)
            map.preferredConfiguration = cfg
        }
    }

    private func updateOverlays(map: MKMapView, coordinator: Coordinator) {
        coordinator.satellites = satellites

        // Refresh annotations & overlays at ~1 Hz bucket or on selection/station/date change
        let bucket = Int(simulatedDate.timeIntervalSince1970)
        let key = "\(selectedSatelliteID)-\(bucket)-\(showAllSatellites)-\(station.name)"
        guard key != coordinator.lastKey || focusTrigger != coordinator.lastFocusTrigger else { return }
        coordinator.lastKey = key

        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)

        // Station annotation
        let stAnn = StationAnnotation(
            coordinate: CLLocationCoordinate2D(latitude: station.latitude, longitude: station.longitude),
            title: "观测站：\(station.name)"
        )
        map.addAnnotation(stAnn)

        // Satellite annotations
        let visibleSats = showAllSatellites ? satellites : satellites.filter { $0.noradID == selectedSatelliteID }
        var selectedObs: SatelliteObservation?
        var selectedSat: SatelliteElement?

        for sat in visibleSats {
            guard let obs = SatellitePropagator.observe(sat, from: station, at: simulatedDate) else { continue }
            let isSelected = sat.noradID == selectedSatelliteID
            if isSelected {
                selectedObs = obs
                selectedSat = sat
            }
            let ann = SatelliteAnnotation(
                noradID: sat.noradID,
                isSelected: isSelected,
                coordinate: CLLocationCoordinate2D(latitude: obs.latitudeDeg, longitude: obs.longitudeDeg),
                title: sat.name,
                subtitle: String(format: "%.0f km · 仰角 %+.0f°", obs.altitudeKm, obs.elevationDeg)
            )
            map.addAnnotation(ann)
        }

        // Selected satellite ground track (split across ±180° antimeridian) & radio horizon circle
        if let sat = selectedSat, let obs = selectedObs {
            let track = SatellitePropagator.orbitTrack(for: sat, around: simulatedDate, pastMinutes: 15, futureMinutes: 90, samples: 108)
            for segment in Self.splitAntimeridian(track) where segment.count >= 2 {
                var coords = segment
                let poly = MKPolyline(coordinates: &coords, count: coords.count)
                poly.title = "orbit"
                map.addOverlay(poly, level: .aboveLabels)
            }

            // Radio line-of-sight ground radius in metres: R_E * acos(R_E / (R_E + h))
            let re = 6_371_000.0
            let h = max(100_000.0, obs.altitudeKm * 1_000.0)
            let groundRadiusMeters = re * acos(min(1, re / (re + h)))
            let circle = MKCircle(
                center: CLLocationCoordinate2D(latitude: obs.latitudeDeg, longitude: obs.longitudeDeg),
                radius: groundRadiusMeters
            )
            circle.title = obs.elevationDeg >= 0 ? "visible" : "approaching"
            map.addOverlay(circle, level: .aboveRoads)

            if focusTrigger != coordinator.lastFocusTrigger {
                coordinator.lastFocusTrigger = focusTrigger
                let targetCoord = focusTrigger > 0
                    ? CLLocationCoordinate2D(latitude: obs.latitudeDeg, longitude: obs.longitudeDeg)
                    : CLLocationCoordinate2D(latitude: station.latitude, longitude: station.longitude)
                let dist: CLLocationDistance = focusTrigger > 0 ? 13_500_000 : 2_800_000
                let cam = MKMapCamera(lookingAtCenter: targetCoord, fromDistance: dist, pitch: 0, heading: 0)
                map.setCamera(cam, animated: true)
            }
        }
    }

    private static func splitAntimeridian(_ pts: [OrbitTrackPoint]) -> [[CLLocationCoordinate2D]] {
        var segments: [[CLLocationCoordinate2D]] = []
        var current: [CLLocationCoordinate2D] = []
        for p in pts {
            if let prev = current.last, abs(p.longitudeDeg - prev.longitude) > 160 {
                if current.count >= 2 { segments.append(current) }
                current = []
            }
            current.append(CLLocationCoordinate2D(latitude: p.latitudeDeg, longitude: p.longitudeDeg))
        }
        if current.count >= 2 { segments.append(current) }
        return segments
    }

    final class StationAnnotation: NSObject, MKAnnotation {
        dynamic var coordinate: CLLocationCoordinate2D
        var title: String?
        init(coordinate: CLLocationCoordinate2D, title: String) {
            self.coordinate = coordinate
            self.title = title
        }
    }

    final class SatelliteAnnotation: NSObject, MKAnnotation {
        let noradID: Int
        let isSelected: Bool
        dynamic var coordinate: CLLocationCoordinate2D
        var title: String?
        var subtitle: String?

        init(noradID: Int, isSelected: Bool, coordinate: CLLocationCoordinate2D, title: String, subtitle: String) {
            self.noradID = noradID
            self.isSelected = isSelected
            self.coordinate = coordinate
            self.title = title
            self.subtitle = subtitle
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var satellites: [SatelliteElement] = []
        var onSelectSatellite: ((SatelliteElement) -> Void)?
        var lastKey = ""
        var lastFocusTrigger = 0
        var lastShowLabels: Bool?

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let poly = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: poly)
                r.strokeColor = NSColor(calibratedRed: 0.30, green: 0.90, blue: 1.0, alpha: 0.92)
                r.lineWidth = 2.4
                return r
            }
            if let circle = overlay as? MKCircle {
                let r = MKCircleRenderer(circle: circle)
                let visible = circle.title == "visible"
                let base = visible
                    ? NSColor(calibratedRed: 0.25, green: 1.0, blue: 0.65, alpha: 1.0)
                    : NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.15, alpha: 1.0)
                r.strokeColor = base.withAlphaComponent(0.85)
                r.fillColor = base.withAlphaComponent(0.11)
                r.lineWidth = 1.8
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let st = annotation as? StationAnnotation {
                let id = "station"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: st, reuseIdentifier: id)
                v.annotation = st
                v.markerTintColor = .systemGreen
                v.glyphImage = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)
                v.canShowCallout = true
                return v
            }
            if let sat = annotation as? SatelliteAnnotation {
                let id = "sat"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: sat, reuseIdentifier: id)
                v.annotation = sat
                v.markerTintColor = sat.isSelected ? .systemOrange : .systemCyan
                v.glyphImage = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
                v.displayPriority = .required
                v.canShowCallout = true
                return v
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let satAnn = view.annotation as? SatelliteAnnotation,
               let sat = satellites.first(where: { $0.noradID == satAnn.noradID }) {
                onSelectSatellite?(sat)
            }
        }
    }
}

// MARK: - Full-Stage / Split-Stage Mission Control Earth Workspace

enum EarthEngineMode: String, CaseIterable, Identifiable {
    case worldWind = "太空轨道 (WorldWind)"
    case flyoverMap = "实景地图 (街道级)"
    var id: String { rawValue }
}

enum WorkspaceLayout: String, CaseIterable, Identifiable {
    case waterfall = "频谱"
    case splitEarth = "分屏星图"
    case fullEarth = "全屏地球"
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .waterfall: return "waveform.path.ecg"
        case .splitEarth: return "rectangle.split.2x1"
        case .fullEarth: return "globe.asia.australia.fill"
        }
    }
}

/// Large interactive WorldWind / Google Earth mission-control stage with time scrubbing and constellation HUD.
struct EarthStageView: View {
    @Environment(RadioController.self) private var radio

    private static let clockFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        @Bindable var radio = radio
        let simDate = radio.simulatedGlobeDate

        VStack(spacing: 0) {
            // Top HUD bar
            HStack(spacing: 10) {
                Picker("", selection: $radio.earthEngineMode) {
                    ForEach(EarthEngineMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(radio.satellites) { sat in
                            let active = sat.noradID == radio.selectedSatelliteID
                            Button {
                                radio.selectedSatelliteID = sat.noradID
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(active ? Theme.accent : Theme.spectrumLine)
                                        .frame(width: 6, height: 6)
                                    Text(shortSatName(sat.name))
                                        .font(.system(size: 11, weight: active ? .semibold : .regular))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(active ? Theme.accent.opacity(0.26) : Color.white.opacity(0.09)))
                                .overlay(Capsule().stroke(active ? Theme.accent : Color.white.opacity(0.12), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    if radio.earthEngineMode == .worldWind {
                        Toggle("云层", isOn: $radio.globeShowClouds)
                            .toggleStyle(.button)
                            .controlSize(.small)
                    } else {
                        Toggle("地名", isOn: $radio.globeShowLabels)
                            .toggleStyle(.button)
                            .controlSize(.small)
                    }
                    Toggle("全星座", isOn: $radio.globeShowAllSatellites)
                        .toggleStyle(.button)
                        .controlSize(.small)

                    Button("本地") { radio.focusGlobeOnStation() }
                        .controlSize(.small)
                    Button("追星") { radio.focusGlobeOnSatellite() }
                        .controlSize(.small)
                    Button(radio.watchdog?.isActive == true ? "停止蹲守" : "自动蹲守") {
                        radio.togglePassWatchdog()
                    }
                    .controlSize(.small)
                    .tint(radio.watchdog?.isActive == true ? Theme.accent : nil)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.panel)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.grid).frame(height: 1) }

            if let dog = radio.watchdog, dog.isActive, !dog.statusBanner.isEmpty {
                HStack(spacing: 8) {
                    Text(dog.statusBanner)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.lcd)
                        .lineLimit(1)
                    Spacer()
                    Text("自动落盘：~/Music/sdr-player/saved_satellite_media")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Theme.display)
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.grid).frame(height: 1) }
            }

            // Center 3D Earth Stage
            Group {
                switch radio.earthEngineMode {
                case .worldWind:
                    GlobeView(
                        station: radio.groundStation,
                        satellites: radio.satellites,
                        selectedSatelliteID: radio.selectedSatelliteID,
                        simulatedDate: simDate,
                        showClouds: radio.globeShowClouds,
                        showAllSatellites: radio.globeShowAllSatellites,
                        nightLightsBoost: radio.globeNightLightsBoost,
                        focusTrigger: radio.globeFocusTrigger,
                        onSelectSatellite: { sat in radio.selectedSatelliteID = sat.noradID }
                    )
                case .flyoverMap:
                    FlyoverMapGlobeView(
                        station: radio.groundStation,
                        satellites: radio.satellites,
                        selectedSatelliteID: radio.selectedSatelliteID,
                        simulatedDate: simDate,
                        showLabels: radio.globeShowLabels,
                        showAllSatellites: radio.globeShowAllSatellites,
                        focusTrigger: radio.globeFocusTrigger,
                        onSelectSatellite: { sat in radio.selectedSatelliteID = sat.noradID }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom Mission-Control Telemetry & Time-Scrubbing Bar
            VStack(spacing: 6) {
                if let sat = radio.selectedSatellite,
                   let obs = SatellitePropagator.observe(sat, from: radio.groundStation, at: simDate) {
                    HStack(spacing: 12) {
                        SignalKindBadge(kind: sat.kind)
                        Text(sat.name)
                            .font(.system(size: 13, weight: .semibold))
                        Text(String(format: "高度 %.0f km · 星下点 %.1f°%@, %.1f°%@",
                                    obs.altitudeKm,
                                    abs(obs.latitudeDeg), obs.latitudeDeg >= 0 ? "N" : "S",
                                    abs(obs.longitudeDeg), obs.longitudeDeg >= 0 ? "E" : "W"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(String(format: "仰角 %+.1f° · 方位 %.0f°(%@) · 多普勒 %+.0f Hz",
                                    obs.elevationDeg, obs.azimuthDeg, obs.compassDirection,
                                    obs.dopplerOffsetHz(nominalHz: sat.downlinkHz)))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(obs.elevationDeg >= 0 ? Theme.lcd : Theme.accent)

                        Spacer()

                        Button("调谐此星 (\(FrequencyFormat.short(sat.downlinkHz)))") {
                            radio.selectAndTuneSatellite(sat)
                        }
                        .controlSize(.small)
                        .tint(Theme.accent)
                    }
                }

                // Time-scrubbing bar (-60 to +360 minutes)
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(radio.globeTimeOffsetMinutes == 0 ? .secondary : Theme.accent)
                    Text(radio.globeTimeOffsetMinutes == 0
                         ? "实时星历 \(Self.clockFmt.string(from: simDate))"
                         : String(format: "推演 %+.0f 分钟 (%@)", radio.globeTimeOffsetMinutes, Self.clockFmt.string(from: simDate)))
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 215, alignment: .leading)

                    Slider(value: $radio.globeTimeOffsetMinutes, in: -60...360, step: 1)

                    if radio.globeTimeOffsetMinutes != 0 {
                        Button("回到实时") {
                            radio.globeTimeOffsetMinutes = 0
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.panel)
            .overlay(alignment: .top) { Rectangle().fill(Theme.grid).frame(height: 1) }
        }
        .background(Color.black)
    }

    private func shortSatName(_ full: String) -> String {
        full.replacingOccurrences(of: "国际空间站 ", with: "")
            .replacingOccurrences(of: " 气象云图", with: "")
            .replacingOccurrences(of: " 业余语音转发", with: "")
            .replacingOccurrences(of: " 业余单边带卫星", with: "")
    }
}
