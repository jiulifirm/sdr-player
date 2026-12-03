import Foundation

/// Observer ground station coordinates (WGS-84 degrees & metres).
public struct GroundStation: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double

    public init(name: String, latitude: Double, longitude: Double, altitude: Double = 50) {
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public static let presets: [GroundStation] = [
        GroundStation(name: "芜湖", latitude: 31.3529, longitude: 118.4331, altitude: 15),
        GroundStation(name: "南京", latitude: 32.0603, longitude: 118.7969, altitude: 20),
        GroundStation(name: "合肥", latitude: 31.8206, longitude: 117.2272, altitude: 30),
        GroundStation(name: "上海", latitude: 31.2304, longitude: 121.4737, altitude: 10),
        GroundStation(name: "杭州", latitude: 30.2741, longitude: 120.1551, altitude: 20),
        GroundStation(name: "北京", latitude: 39.9042, longitude: 116.4074, altitude: 45),
        GroundStation(name: "广州", latitude: 23.1291, longitude: 113.2644, altitude: 20),
        GroundStation(name: "深圳", latitude: 22.5431, longitude: 114.0579, altitude: 20),
        GroundStation(name: "成都", latitude: 30.5728, longitude: 104.0668, altitude: 500),
        GroundStation(name: "武汉", latitude: 30.5928, longitude: 114.3055, altitude: 30),
        GroundStation(name: "西安", latitude: 34.3416, longitude: 108.9398, altitude: 400),
    ]
}

/// Parsed NORAD Two-Line Element set for a satellite, paired with its radio downlink metadata.
public struct SatelliteElement: Identifiable, Codable, Hashable, Sendable {
    public let noradID: Int
    public let name: String
    public let downlinkHz: Double
    public let mode: DemodMode
    public let bandwidth: Double
    public let kind: SignalKind
    public var line1: String
    public var line2: String

    public var id: Int { noradID }
}

/// Instantaneous topocentric look angles and Doppler shift for a satellite.
public struct SatelliteObservation: Sendable {
    public let date: Date
    public let azimuthDeg: Double
    public let elevationDeg: Double
    public let rangeKm: Double
    /// Positive when receding, negative when approaching (km/s).
    public let rangeRateKmPerSec: Double
    /// Sub-satellite geodetic latitude / longitude (degrees) and orbital altitude (km).
    public let latitudeDeg: Double
    public let longitudeDeg: Double
    public let altitudeKm: Double

    private static let speedOfLightKmPerSec = 299_792.458

    /// Observed downlink frequency in Hz including relativistic/classical radial Doppler shift.
    public func dopplerFrequency(nominalHz: Double) -> Double {
        nominalHz * (1.0 - rangeRateKmPerSec / Self.speedOfLightKmPerSec)
    }

    public func dopplerOffsetHz(nominalHz: Double) -> Double {
        dopplerFrequency(nominalHz: nominalHz) - nominalHz
    }

    public var compassDirection: String {
        let dirs = ["北", "东北", "东", "东南", "南", "西南", "西", "西北"]
        let idx = Int(((azimuthDeg + 22.5).truncatingRemainder(dividingBy: 360)) / 45) % 8
        return dirs[max(0, idx)]
    }
}

/// A predicted overhead pass above `minElevationDeg`.
public struct SatellitePass: Identifiable, Sendable {
    public let id: String
    public let satellite: SatelliteElement
    public let startTime: Date
    public let maxTime: Date
    public let endTime: Date
    public let maxElevationDeg: Double
    public let startAzimuthDeg: Double
    public let maxAzimuthDeg: Double
    public let endAzimuthDeg: Double

    public var durationSeconds: TimeInterval { endTime.timeIntervalSince(startTime) }
}

/// Decoded classical Keplerian orbital elements (轨道六根数) and derived apsides/period from a TLE.
public struct OrbitalParameters: Sendable {
    public let noradID: Int
    public let epochDate: Date
    public let inclinationDeg: Double
    public let raanDeg: Double
    public let eccentricity: Double
    public let argOfPerigeeDeg: Double
    public let meanAnomalyDeg: Double
    public let meanMotionRevPerDay: Double
    public let periodMinutes: Double
    public let semiMajorAxisKm: Double
    public let perigeeAltitudeKm: Double
    public let apogeeAltitudeKm: Double
}

/// Earth-fixed sub-satellite point + altitude used to render 3D orbit ribbons and ground tracks.
public struct OrbitTrackPoint: Sendable {
    public let date: Date
    public let latitudeDeg: Double
    public let longitudeDeg: Double
    public let altitudeKm: Double
}

/// Near-Earth SGP4 / J2 secular + short-period propagator, pass predictor, and CelesTrak TLE updater.
public enum SatellitePropagator {
    private static let mu = 398_600.8            // km^3 / s^2
    private static let earthRadius = 6_378.135   // km (WGS-72 / SGP4)
    private static let j2 = 0.001082616
    private static let ke = 0.0743669161         // er^(3/2) / min
    private static let earthOmega = 7.2921151467e-5 // rad/s

    public static let defaultCatalog: [SatelliteElement] = [
        SatelliteElement(
            noradID: 25544, name: "国际空间站 ISS", downlinkHz: 145_800_000,
            mode: .nfm, bandwidth: 16_000, kind: .sstv,
            line1: "1 25544U 98067A   26337.07034294  .00006563  00000+0  12413-3 0  9993",
            line2: "2 25544  51.6310 184.3015 0007384  89.8975 270.2860 15.49694823597937"
        ),
        SatelliteElement(
            noradID: 48274, name: "中国空间站 天宫 CSS", downlinkHz: 437_550_000,
            mode: .nfm, bandwidth: 16_000, kind: .voice,
            line1: "1 48274U 21035A   26337.12794409  .00015664  00000+0  19214-3 0  9994",
            line2: "2 48274  41.4711  15.2853 0008734 342.6689  17.3850 15.59943919319551"
        ),
        SatelliteElement(
            noradID: 57166, name: "Meteor-M N2-3 气象云图", downlinkHz: 137_900_000,
            mode: .wfm, bandwidth: 140_000, kind: .digitalImage,
            line1: "1 57166U 23091A   26337.28939713 -.00000015  00000+0  12048-4 0  9998",
            line2: "2 57166  98.5870  28.6089 0004686  50.3462 309.8130 14.24057674178584"
        ),
        SatelliteElement(
            noradID: 59051, name: "Meteor-M N2-4 气象云图", downlinkHz: 137_900_000,
            mode: .wfm, bandwidth: 140_000, kind: .digitalImage,
            line1: "1 59051U 24039A   26337.28464593 -.00000007  00000+0  16564-4 0  9993",
            line2: "2 59051  98.7271 294.6529 0007878  46.5165 313.6667 14.22445026143303"
        ),
        SatelliteElement(
            noradID: 27607, name: "SO-50 业余语音转发", downlinkHz: 436_795_000,
            mode: .nfm, bandwidth: 15_000, kind: .voice,
            line1: "1 27607U 02058C   26336.98793234  .00000707  00000+0  10114-3 0  9995",
            line2: "2 27607  64.5525 326.5968 0066414 231.1835 128.3331 14.83377452289491"
        ),
        SatelliteElement(
            noradID: 43017, name: "AO-91 业余语音转发", downlinkHz: 145_960_000,
            mode: .nfm, bandwidth: 15_000, kind: .voice,
            line1: "1 43017U 17073E   26337.09046158  .00005173  00000+0  21444-3 0  9990",
            line2: "2 43017  97.4438 200.8545 0145712 103.9270 257.8218 15.15058830490943"
        ),
        SatelliteElement(
            noradID: 44909, name: "RS-44 业余单边带卫星", downlinkHz: 435_640_000,
            mode: .usb, bandwidth: 2_700, kind: .voice,
            line1: "1 44909U 19096E   26337.10869384  .00000010  00000+0 -12529-4 0  9995",
            line2: "2 44909  82.5220 227.4481 0218420 109.3137 253.1725 12.79750360323953"
        ),
        SatelliteElement(
            noradID: 43678, name: "PO-101 (Diwata-2) 业余语音", downlinkHz: 437_500_000,
            mode: .nfm, bandwidth: 15_000, kind: .voice,
            line1: "1 43678U 18084H   26337.25959265  .00001689  00000+0  13733-3 0  9996",
            line2: "2 43678  98.1182 180.9131 0011383 337.2073  22.8643 15.01001639441575"
        ),
    ]

    // MARK: - Observation & Pass Prediction

    public static func observe(_ sat: SatelliteElement, from station: GroundStation, at date: Date) -> SatelliteObservation? {
        guard let parsed = ParsedTLE(line1: sat.line1, line2: sat.line2) else { return nil }
        let jd = julianDate(for: date)
        let tsinceMin = (jd - parsed.epochJD) * 1440.0

        let (rTEME, vTEME) = parsed.propagateTEME(minutesSinceEpoch: tsinceMin)
        let gmst = gmstRadians(julianDate: jd)
        let cosG = cos(gmst), sinG = sin(gmst)

        // Rotate TEME -> ECEF (accounting for Earth rotation in velocity)
        let rx =  cosG * rTEME.0 + sinG * rTEME.1
        let ry = -sinG * rTEME.0 + cosG * rTEME.1
        let rz =  rTEME.2

        let vxRot =  cosG * vTEME.0 + sinG * vTEME.1
        let vyRot = -sinG * vTEME.0 + cosG * vTEME.1
        let vx = vxRot + earthOmega * ry
        let vy = vyRot - earthOmega * rx
        let vz = vTEME.2

        // Sub-satellite lat/lon & altitude
        let rMag = sqrt(rx * rx + ry * ry + rz * rz)
        let rHoriz = hypot(rx, ry)
        let satLat = atan2(rz, rHoriz) * 180 / .pi
        let satLon = atan2(ry, rx) * 180 / .pi
        let satAlt = max(100, rMag - earthRadius)

        // Station WGS-84 ECEF
        let lat = station.latitude * .pi / 180
        let lon = station.longitude * .pi / 180
        let a = 6_378.137
        let e2 = 0.00669437999014
        let sinLat = sin(lat), cosLat = cos(lat)
        let sinLon = sin(lon), cosLon = cos(lon)
        let nPrime = a / sqrt(1 - e2 * sinLat * sinLat)
        let altKm = station.altitude / 1_000.0
        let ox = (nPrime + altKm) * cosLat * cosLon
        let oy = (nPrime + altKm) * cosLat * sinLon
        let oz = (nPrime * (1 - e2) + altKm) * sinLat

        let dx = rx - ox, dy = ry - oy, dz = rz - oz
        let range = sqrt(dx * dx + dy * dy + dz * dz)
        guard range > 1e-3 else { return nil }
        let rangeRate = (dx * vx + dy * vy + dz * vz) / range

        // Project onto local East-North-Up frame
        let east  = -sinLon * dx + cosLon * dy
        let north = -sinLat * cosLon * dx - sinLat * sinLon * dy + cosLat * dz
        let up    =  cosLat * cosLon * dx + cosLat * sinLon * dy + sinLat * dz

        let el = asin(max(-1, min(1, up / range))) * 180 / .pi
        var az = atan2(east, north) * 180 / .pi
        if az < 0 { az += 360 }

        return SatelliteObservation(
            date: date, azimuthDeg: az, elevationDeg: el,
            rangeKm: range, rangeRateKmPerSec: rangeRate,
            latitudeDeg: satLat, longitudeDeg: satLon, altitudeKm: satAlt
        )
    }

    /// Predicts passes over the next `hours` exceeding `minElevationDeg`.
    public static func predictPasses(
        for satellites: [SatelliteElement],
        station: GroundStation,
        from startDate: Date = Date(),
        hours: Double = 24,
        minElevationDeg: Double = 15
    ) -> [SatellitePass] {
        var passes: [SatellitePass] = []
        let endDate = startDate.addingTimeInterval(hours * 3_600)
        let coarseStep: TimeInterval = 45

        for sat in satellites {
            var t = startDate
            var inPass = false
            var riseDate = startDate
            var riseAz = 0.0
            var bestDate = startDate
            var bestEl = -90.0
            var prevObs: SatelliteObservation?

            while t <= endDate {
                guard let obs = observe(sat, from: station, at: t) else { break }
                if obs.elevationDeg >= 0 {
                    if !inPass {
                        inPass = true
                        // Refine AOS between t - coarseStep and t
                        let refinedAOS = refineHorizonCrossing(sat: sat, station: station, low: prevObs?.date ?? t, high: t, rising: true)
                        riseDate = refinedAOS.date
                        riseAz = refinedAOS.azimuthDeg
                        bestDate = obs.date
                        bestEl = obs.elevationDeg
                    } else if obs.elevationDeg > bestEl {
                        bestEl = obs.elevationDeg
                        bestDate = obs.date
                    }
                } else if inPass {
                    inPass = false
                    // Refine peak around bestDate (±coarseStep) at 5s steps
                    var peakObs = observe(sat, from: station, at: bestDate) ?? obs
                    for dt in stride(from: -coarseStep, through: coarseStep, by: 5) {
                        if let cand = observe(sat, from: station, at: bestDate.addingTimeInterval(dt)),
                           cand.elevationDeg > peakObs.elevationDeg {
                            peakObs = cand
                        }
                    }
                    if peakObs.elevationDeg >= minElevationDeg {
                        let refinedLOS = refineHorizonCrossing(sat: sat, station: station, low: prevObs?.date ?? bestDate, high: t, rising: false)
                        passes.append(SatellitePass(
                            id: "\(sat.noradID)-\(Int(riseDate.timeIntervalSince1970))",
                            satellite: sat,
                            startTime: riseDate,
                            maxTime: peakObs.date,
                            endTime: refinedLOS.date,
                            maxElevationDeg: peakObs.elevationDeg,
                            startAzimuthDeg: riseAz,
                            maxAzimuthDeg: peakObs.azimuthDeg,
                            endAzimuthDeg: refinedLOS.azimuthDeg
                        ))
                    }
                    bestEl = -90
                }
                prevObs = obs
                t = t.addingTimeInterval(coarseStep)
            }
        }
        return passes.sorted { $0.startTime < $1.startTime }
    }

    private static func refineHorizonCrossing(
        sat: SatelliteElement, station: GroundStation, low: Date, high: Date, rising: Bool
    ) -> SatelliteObservation {
        var a = low, b = high
        for _ in 0..<6 {
            let mid = a.addingTimeInterval(b.timeIntervalSince(a) * 0.5)
            guard let obs = observe(sat, from: station, at: mid) else { break }
            if (obs.elevationDeg >= 0) == rising {
                b = mid
            } else {
                a = mid
            }
        }
        return observe(sat, from: station, at: b) ?? SatelliteObservation(
            date: b, azimuthDeg: 0, elevationDeg: 0, rangeKm: 0, rangeRateKmPerSec: 0,
            latitudeDeg: 0, longitudeDeg: 0, altitudeKm: 400
        )
    }

    // MARK: - Orbital Elements, 3D Orbit Track, Footprint & Sky Radar Helpers

    /// Parses classical Keplerian orbital elements and apogee/perigee heights from a satellite's TLE.
    public static func orbitalParameters(for sat: SatelliteElement) -> OrbitalParameters? {
        guard let p = ParsedTLE(line1: sat.line1, line2: sat.line2) else { return nil }
        let revPerDay = p.n0RadPerMin * 1440.0 / (2 * .pi)
        let periodMin = 1440.0 / revPerDay
        let nRadSec = p.n0RadPerMin / 60.0
        let aKm = pow(mu / (nRadSec * nRadSec), 1.0 / 3.0)
        let perigee = aKm * (1 - p.ecc) - earthRadius
        let apogee = aKm * (1 + p.ecc) - earthRadius
        let epochUnix = (p.epochJD - 2_440_587.5) * 86_400.0
        return OrbitalParameters(
            noradID: p.noradID,
            epochDate: Date(timeIntervalSince1970: epochUnix),
            inclinationDeg: p.inclRad * 180 / .pi,
            raanDeg: p.raanRad * 180 / .pi,
            eccentricity: p.ecc,
            argOfPerigeeDeg: p.argpRad * 180 / .pi,
            meanAnomalyDeg: p.meanAnomRad * 180 / .pi,
            meanMotionRevPerDay: revPerDay,
            periodMinutes: periodMin,
            semiMajorAxisKm: aKm,
            perigeeAltitudeKm: perigee,
            apogeeAltitudeKm: apogee
        )
    }

    /// Samples ~1 orbital revolution (`-15 min` to `+90 min`) in Earth-fixed coordinates for the 3D globe.
    public static func orbitTrack(
        for sat: SatelliteElement,
        around centerDate: Date = Date(),
        pastMinutes: Double = 15,
        futureMinutes: Double = 90,
        samples: Int = 96
    ) -> [OrbitTrackPoint] {
        let dummy = GroundStation(name: "ref", latitude: 0, longitude: 0)
        let totalSec = (pastMinutes + futureMinutes) * 60.0
        let start = centerDate.addingTimeInterval(-pastMinutes * 60.0)
        let step = totalSec / Double(max(samples - 1, 1))
        var pts: [OrbitTrackPoint] = []
        pts.reserveCapacity(samples)
        for i in 0..<samples {
            let d = start.addingTimeInterval(Double(i) * step)
            if let obs = observe(sat, from: dummy, at: d) {
                pts.append(OrbitTrackPoint(
                    date: d, latitudeDeg: obs.latitudeDeg, longitudeDeg: obs.longitudeDeg, altitudeKm: obs.altitudeKm
                ))
            }
        }
        return pts
    }

    /// Computes the radio horizon footprint circle `(latDeg, lonDeg)` around a sub-satellite point.
    public static func footprintCircle(
        latitudeDeg: Double,
        longitudeDeg: Double,
        altitudeKm: Double,
        segments: Int = 64
    ) -> [(Double, Double)] {
        let ratio = earthRadius / (earthRadius + max(50, altitudeKm))
        let centralAngle = acos(min(1, max(-1, ratio))) // radians
        let lat0 = latitudeDeg * .pi / 180
        let lon0 = longitudeDeg * .pi / 180
        let sinLat0 = sin(lat0), cosLat0 = cos(lat0)
        let sinD = sin(centralAngle), cosD = cos(centralAngle)

        var ring: [(Double, Double)] = []
        ring.reserveCapacity(segments + 1)
        for i in 0...segments {
            let brg = Double(i) / Double(segments) * 2 * .pi
            let sinLat = sinLat0 * cosD + cosLat0 * sinD * cos(brg)
            let lat = asin(min(1, max(-1, sinLat)))
            let lon = lon0 + atan2(sin(brg) * sinD * cosLat0, cosD - sinLat0 * sinLat)
            var lonDeg = (lon * 180 / .pi).truncatingRemainder(dividingBy: 360)
            if lonDeg > 180 { lonDeg -= 360 } else if lonDeg < -180 { lonDeg += 360 }
            ring.append((lat * 180 / .pi, lonDeg))
        }
        return ring
    }

    /// Samples `(azimuthDeg, elevationDeg)` along a pass for rendering on a polar sky radar plot.
    public static func passSkyTrack(
        pass: SatellitePass,
        station: GroundStation,
        steps: Int = 36
    ) -> [(azimuthDeg: Double, elevationDeg: Double)] {
        let dur = pass.durationSeconds
        guard dur > 1 else { return [] }
        var out: [(Double, Double)] = []
        out.reserveCapacity(steps + 1)
        for i in 0...steps {
            let t = pass.startTime.addingTimeInterval(dur * Double(i) / Double(steps))
            if let obs = observe(pass.satellite, from: station, at: t) {
                out.append((obs.azimuthDeg, max(0, obs.elevationDeg)))
            }
        }
        return out
    }

    /// Parses a user-supplied 2-line or 3-line TLE block into a `SatelliteElement`.
    public static func parseCustomTLE(
        tleText: String,
        fallbackName: String,
        downlinkMHz: Double,
        mode: DemodMode,
        kind: SignalKind
    ) -> SatelliteElement? {
        let lines = tleText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }
        let l1Index = lines.firstIndex { $0.hasPrefix("1 ") }
        guard let i1 = l1Index, i1 + 1 < lines.count, lines[i1 + 1].hasPrefix("2 ") else { return nil }
        let line1 = lines[i1]
        let line2 = lines[i1 + 1]
        guard let parsed = ParsedTLE(line1: line1, line2: line2) else { return nil }
        let title: String
        if i1 > 0 && !lines[i1 - 1].hasPrefix("1 ") && !lines[i1 - 1].hasPrefix("2 ") {
            title = lines[i1 - 1]
        } else {
            title = fallbackName.isEmpty ? "NORAD \(parsed.noradID)" : fallbackName
        }
        let bw: Double = kind == .digitalImage ? 140_000 : (mode == .nfm ? 15_000 : mode.defaultBandwidth)
        return SatelliteElement(
            noradID: parsed.noradID,
            name: title,
            downlinkHz: downlinkMHz * 1e6,
            mode: mode,
            bandwidth: bw,
            kind: kind,
            line1: line1,
            line2: line2
        )
    }

    /// Computes the astronomical sub-solar geodetic point `(latitudeDeg, longitudeDeg)` for a given UTC instant,
    /// used to render the real-time day/night solar terminator and city night lights on the 3D globe.
    public static func subsolarPoint(at date: Date = Date()) -> (latitudeDeg: Double, longitudeDeg: Double) {
        let jd = julianDate(for: date)
        let d = jd - 2_451_545.0
        let meanLon = (280.460 + 0.9856474 * d).truncatingRemainder(dividingBy: 360)
        let meanAnom = ((357.528 + 0.9856003 * d).truncatingRemainder(dividingBy: 360)) * .pi / 180
        let eclipticLon = (meanLon + 1.915 * sin(meanAnom) + 0.020 * sin(2 * meanAnom)) * .pi / 180
        let obliquity = (23.439 - 0.0000004 * d) * .pi / 180

        let decl = asin(sin(obliquity) * sin(eclipticLon))
        let ra = atan2(cos(obliquity) * sin(eclipticLon), cos(eclipticLon))
        let gmst = gmstRadians(julianDate: jd)
        var lonDeg = (ra - gmst) * 180 / .pi
        lonDeg = lonDeg.truncatingRemainder(dividingBy: 360)
        if lonDeg > 180 { lonDeg -= 360 }
        if lonDeg < -180 { lonDeg += 360 }
        return (decl * 180 / .pi, lonDeg)
    }

    // MARK: - Live CelesTrak TLE Update

    /// Downloads current 3-line TLEs from CelesTrak (one integer CATNR per query) and returns raw combined TLE text.
    public static func fetchTLEText(for noradIDs: [Int]) async -> String {
        await withTaskGroup(of: String?.self) { group in
            for id in Set(noradIDs) {
                group.addTask {
                    guard let url = URL(string: "https://celestrak.org/NORAD/elements/gp.php?CATNR=\(id)&FORMAT=TLE") else {
                        return nil
                    }
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 10
                    guard let (data, _) = try? await URLSession.shared.data(for: request),
                          let text = String(data: data, encoding: .utf8),
                          text.contains("1 ") else { return nil }
                    return text
                }
            }
            var chunks: [String] = []
            for await chunk in group {
                if let chunk { chunks.append(chunk) }
            }
            return chunks.joined(separator: "\n")
        }
    }

    /// Downloads current 3-line TLEs from CelesTrak for the given catalog and returns updated elements.
    public static func fetchUpdatedCatalog(from current: [SatelliteElement]) async throws -> [SatelliteElement] {
        let text = await fetchTLEText(for: current.map(\.noradID))
        guard text.contains("1 ") else { return current }
        return applyTLEText(text, to: current)
    }

    public static func applyTLEText(_ text: String, to catalog: [SatelliteElement]) -> [SatelliteElement] {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var byID: [Int: (String, String)] = [:]
        var i = 0
        while i + 1 < lines.count {
            if lines[i].hasPrefix("1 "), lines[i + 1].hasPrefix("2 "),
               let parsed = ParsedTLE(line1: lines[i], line2: lines[i + 1]) {
                byID[parsed.noradID] = (lines[i], lines[i + 1])
                i += 2
            } else {
                i += 1
            }
        }
        return catalog.map { item in
            guard let (l1, l2) = byID[item.noradID] else { return item }
            var copy = item
            copy.line1 = l1
            copy.line2 = l2
            return copy
        }
    }

    // MARK: - Time & Internal SGP4 Math

    private static func julianDate(for date: Date) -> Double {
        date.timeIntervalSince1970 / 86_400.0 + 2_440_587.5
    }

    private static func gmstRadians(julianDate jd: Double) -> Double {
        let d = jd - 2_451_545.0
        let t = d / 36_525.0
        var deg = 280.46061837 + 360.98564736629 * d + 0.000387933 * t * t - t * t * t / 38_710_000.0
        deg = deg.truncatingRemainder(dividingBy: 360.0)
        if deg < 0 { deg += 360.0 }
        return deg * .pi / 180.0
    }

    private struct ParsedTLE {
        let noradID: Int
        let epochJD: Double
        let inclRad: Double
        let raanRad: Double
        let ecc: Double
        let argpRad: Double
        let meanAnomRad: Double
        let nDotRevPerDay2: Double
        let n0RadPerMin: Double

        init?(line1: String, line2: String) {
            guard line1.count >= 52, line2.count >= 63 else { return nil }
            func slice(_ s: String, _ a: Int, _ b: Int) -> String {
                let start = s.index(s.startIndex, offsetBy: a)
                let end = s.index(s.startIndex, offsetBy: min(b, s.count))
                return String(s[start..<end]).trimmingCharacters(in: .whitespaces)
            }
            guard let id = Int(slice(line2, 2, 7)),
                  let yy = Int(slice(line1, 18, 20)),
                  let epochDay = Double(slice(line1, 20, 32)),
                  let incl = Double(slice(line2, 8, 16)),
                  let raan = Double(slice(line2, 17, 25)),
                  let eccMant = Double("0." + slice(line2, 26, 33)),
                  let argp = Double(slice(line2, 34, 42)),
                  let ma = Double(slice(line2, 43, 51)),
                  let mm = Double(slice(line2, 52, 63)),
                  mm > 0.05 else { return nil }

            noradID = id
            let year = yy < 57 ? 2000 + yy : 1900 + yy
            var comps = DateComponents()
            comps.calendar = Calendar(identifier: .gregorian)
            comps.timeZone = TimeZone(secondsFromGMT: 0)
            comps.year = year; comps.month = 1; comps.day = 1
            let jan1 = comps.date ?? Date(timeIntervalSince1970: 0)
            epochJD = SatellitePropagator.julianDate(for: jan1) + (epochDay - 1.0)

            inclRad = incl * .pi / 180
            raanRad = raan * .pi / 180
            ecc = min(max(eccMant, 1e-7), 0.95)
            argpRad = argp * .pi / 180
            meanAnomRad = ma * .pi / 180
            nDotRevPerDay2 = Double(slice(line1, 33, 43)) ?? 0
            n0RadPerMin = mm * (2 * .pi / 1440.0)
        }

        /// Propagates TEME position (km) and velocity (km/s) at `minutesSinceEpoch`.
        func propagateTEME(minutesSinceEpoch tsince: Double) -> ((Double, Double, Double), (Double, Double, Double)) {
            let cosI = cos(inclRad), sinI = sin(inclRad)
            let theta2 = cosI * cosI
            let x3thm1 = 3 * theta2 - 1
            let beta2 = 1 - ecc * ecc
            let beta = sqrt(beta2)

            // Recover Brouwer mean motion & semi-major axis (in Earth radii)
            let a1 = pow(SatellitePropagator.ke / n0RadPerMin, 2.0 / 3.0)
            let del1 = 0.75 * SatellitePropagator.j2 * x3thm1 / (a1 * a1 * beta * beta2)
            let a0 = a1 * (1 - del1 / 3 - del1 * del1 - (134.0 / 81.0) * del1 * del1 * del1)
            let del0 = 0.75 * SatellitePropagator.j2 * x3thm1 / (a0 * a0 * beta * beta2)
            let n0dp = n0RadPerMin / (1 + del0)
            let a0dp = a0 / (1 - del0) // Earth radii

            let p = a0dp * beta2
            let j2OverP2 = SatellitePropagator.j2 / (p * p)

            // Secular J2 rates (rad/min)
            let raanDot = -1.5 * j2OverP2 * n0dp * cosI
            let argpDot =  0.75 * j2OverP2 * n0dp * (5 * theta2 - 1)
            let mDot    =  n0dp * (1 + 0.75 * j2OverP2 * beta * x3thm1)
            let nDotRadMin2 = nDotRevPerDay2 * (2 * .pi / (1440.0 * 1440.0))

            let raan = raanRad + raanDot * tsince
            let argp = argpRad + argpDot * tsince
            var m = (meanAnomRad + mDot * tsince + nDotRadMin2 * tsince * tsince).truncatingRemainder(dividingBy: 2 * .pi)
            if m < 0 { m += 2 * .pi }

            // Solve Kepler's equation E - e*sin(E) = M
            var E = m
            for _ in 0..<6 {
                let f = E - ecc * sin(E) - m
                let fp = 1 - ecc * cos(E)
                E -= f / fp
            }

            let sinE = sin(E), cosE = cos(E)
            let nu = 2 * atan2(sqrt(1 + ecc) * sin(E / 2), sqrt(1 - ecc) * cos(E / 2))
            let u0 = argp + nu
            let rEr = a0dp * (1 - ecc * cosE)
            let rDotErPerMin = (SatellitePropagator.ke * sqrt(a0dp) / rEr) * ecc * sinE
            let rfDotErPerMin = (SatellitePropagator.ke * sqrt(p)) / rEr

            // Short-period J2 osculating corrections
            let sin2u = sin(2 * u0), cos2u = cos(2 * u0)
            let rkEr = rEr * (1 - 0.75 * j2OverP2 * beta * x3thm1) + 0.25 * SatellitePropagator.j2 * (1 - theta2) * cos2u / p
            let uk = u0 - 0.125 * j2OverP2 * (7 * theta2 - 1) * sin2u
            let raanK = raan + 0.75 * j2OverP2 * cosI * sin2u
            let inclK = inclRad + 0.75 * j2OverP2 * cosI * sinI * cos2u

            let rkKm = rkEr * SatellitePropagator.earthRadius
            let rDotKmS = rDotErPerMin * SatellitePropagator.earthRadius / 60.0
            let rfDotKmS = rfDotErPerMin * SatellitePropagator.earthRadius / 60.0

            let sinU = sin(uk), cosU = cos(uk)
            let sinO = sin(raanK), cosO = cos(raanK)
            let sinIK = sin(inclK), cosIK = cos(inclK)

            let ux = -sinO * cosIK * sinU + cosO * cosU
            let uy =  cosO * cosIK * sinU + sinO * cosU
            let uz =  sinIK * sinU

            let vxDir = -sinO * cosIK * cosU - cosO * sinU
            let vyDir =  cosO * cosIK * cosU - sinO * sinU
            let vzDir =  sinIK * cosU

            let pos = (rkKm * ux, rkKm * uy, rkKm * uz)
            let vel = (rDotKmS * ux + rfDotKmS * vxDir,
                       rDotKmS * uy + rfDotKmS * vyDir,
                       rDotKmS * uz + rfDotKmS * vzDir)
            return (pos, vel)
        }
    }
}
