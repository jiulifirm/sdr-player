import AppKit
import CoreGraphics
import SceneKit
import SDRCore
import simd
import SwiftUI

/// Interactive 3D Earth globe showing continents, ground station, 3D satellite orbit ribbon,
/// live satellite position + nadir drop-line, and radio horizon footprint circle.
struct GlobeView: NSViewRepresentable {
    let station: GroundStation
    let observation: SatelliteObservation?
    let orbitTrack: [OrbitTrackPoint]
    let focusTrigger: Int

    func makeCoordinator() -> GlobeCoordinator {
        GlobeCoordinator()
    }

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.cameraNode
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.backgroundColor = NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.07, alpha: 1.0)
        view.antialiasingMode = .multisampling4X
        context.coordinator.scnView = view
        GlobeCoordinator.current = context.coordinator
        context.coordinator.update(station: station, observation: observation, track: orbitTrack, focusTrigger: focusTrigger)
        return view
    }

    func updateNSView(_ nsView: SCNView, context: Context) {
        GlobeCoordinator.current = context.coordinator
        context.coordinator.update(station: station, observation: observation, track: orbitTrack, focusTrigger: focusTrigger)
    }
}

@MainActor
final class GlobeCoordinator {
    nonisolated(unsafe) static weak var current: GlobeCoordinator?

    let scene = SCNScene()
    let cameraNode = SCNNode()
    weak var scnView: SCNView?

    private let earthNode = SCNNode()
    private let stationNode = SCNNode()
    private let satNode = SCNNode()
    private let nadirNode = SCNNode()
    private let orbitNode = SCNNode()
    private let footprintNode = SCNNode()

    private var lastTrackKey = ""
    private var lastFocusTrigger = -1

    init() {
        setupScene()
    }

    private func setupScene() {
        // Earth sphere with exact matching UV parametrization
        earthNode.geometry = Self.makeUVSphere(radius: 1.0, latSteps: 48, lonSteps: 96)
        let earthMat = SCNMaterial()
        earthMat.diffuse.contents = EarthTexture.shared
        earthMat.emission.contents = EarthTexture.emissionShared
        earthMat.specular.contents = NSColor(white: 0.22, alpha: 1.0)
        earthMat.shininess = 18
        earthMat.fresnelExponent = 2.5
        earthNode.geometry?.materials = [earthMat]
        scene.rootNode.addChildNode(earthNode)

        // Subtle translucent atmosphere shell
        let atmo = SCNNode(geometry: Self.makeUVSphere(radius: 1.022, latSteps: 32, lonSteps: 64))
        let atmoMat = SCNMaterial()
        atmoMat.diffuse.contents = NSColor.clear
        atmoMat.emission.contents = NSColor(calibratedRed: 0.18, green: 0.55, blue: 0.95, alpha: 0.12)
        atmoMat.transparent.contents = NSColor(white: 1.0, alpha: 0.14)
        atmoMat.blendMode = .add
        atmoMat.isDoubleSided = false
        atmo.geometry?.materials = [atmoMat]
        scene.rootNode.addChildNode(atmo)

        // Station beacon (green)
        let stSphere = SCNSphere(radius: 0.024)
        let stMat = SCNMaterial()
        stMat.diffuse.contents = NSColor.systemGreen
        stMat.emission.contents = NSColor(calibratedRed: 0.3, green: 1.0, blue: 0.6, alpha: 1.0)
        stSphere.materials = [stMat]
        stationNode.geometry = stSphere
        scene.rootNode.addChildNode(stationNode)

        // Satellite marker (glowing amber orb)
        let satSphere = SCNSphere(radius: 0.032)
        let satMat = SCNMaterial()
        satMat.diffuse.contents = NSColor.systemOrange
        satMat.emission.contents = NSColor(calibratedRed: 1.0, green: 0.65, blue: 0.15, alpha: 1.0)
        satSphere.materials = [satMat]
        satNode.geometry = satSphere
        scene.rootNode.addChildNode(satNode)

        scene.rootNode.addChildNode(nadirNode)
        scene.rootNode.addChildNode(orbitNode)
        scene.rootNode.addChildNode(footprintNode)

        // Lighting
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 520
        ambient.light?.color = NSColor(calibratedRed: 0.75, green: 0.85, blue: 1.0, alpha: 1.0)
        scene.rootNode.addChildNode(ambient)

        let sun = SCNNode()
        sun.light = SCNLight()
        sun.light?.type = .directional
        sun.light?.intensity = 780
        sun.eulerAngles = SCNVector3(-0.4, 0.8, 0)
        scene.rootNode.addChildNode(sun)

        // Camera
        let cam = SCNCamera()
        cam.fieldOfView = 40
        cam.zNear = 0.1
        cam.zFar = 20
        cameraNode.camera = cam
        aimCamera(latDeg: 30, lonDeg: 112, distance: 3.15)
        scene.rootNode.addChildNode(cameraNode)
    }

    func update(station: GroundStation, observation: SatelliteObservation?, track: [OrbitTrackPoint], focusTrigger: Int) {
        // 1. Ground station pin
        let stPos = Self.latLonToXYZ(latDeg: station.latitude, lonDeg: station.longitude, radius: 1.006)
        stationNode.simdPosition = stPos

        // 2. 3D Orbit ribbon (rebuild every ~30s or when satellite changes)
        let trackKey = "\(track.first?.latitudeDeg ?? 0)-\(track.count)"
        if trackKey != lastTrackKey, track.count >= 2 {
            lastTrackKey = trackKey
            let pts = track.map {
                let r = Float(1.0 + max(120, $0.altitudeKm) / 6_378.135)
                return Self.latLonToXYZ(latDeg: $0.latitudeDeg, lonDeg: $0.longitudeDeg, radius: r)
            }
            orbitNode.geometry = Self.makeRibbon(
                points: pts, halfWidth: 0.011,
                color: NSColor(calibratedRed: 0.35, green: 0.88, blue: 1.0, alpha: 0.88)
            )
        }

        // 3. Satellite live marker + nadir line + horizon footprint circle
        if let obs = observation {
            satNode.isHidden = false
            nadirNode.isHidden = false
            footprintNode.isHidden = false

            let satRadius = Float(1.0 + max(120, obs.altitudeKm) / 6_378.135)
            let satPos = Self.latLonToXYZ(latDeg: obs.latitudeDeg, lonDeg: obs.longitudeDeg, radius: satRadius)
            let subPos = Self.latLonToXYZ(latDeg: obs.latitudeDeg, lonDeg: obs.longitudeDeg, radius: 1.002)
            satNode.simdPosition = satPos
            nadirNode.geometry = Self.makeRibbon(
                points: [subPos, satPos], halfWidth: 0.006,
                color: NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.15, alpha: 0.85)
            )

            let ringLatLon = SatellitePropagator.footprintCircle(
                latitudeDeg: obs.latitudeDeg, longitudeDeg: obs.longitudeDeg, altitudeKm: obs.altitudeKm, segments: 64
            )
            let ringPts = ringLatLon.map { Self.latLonToXYZ(latDeg: $0.0, lonDeg: $0.1, radius: 1.005) }
            let visible = obs.elevationDeg >= 0
            let fpColor = visible
                ? NSColor(calibratedRed: 0.35, green: 1.0, blue: 0.72, alpha: 0.92)
                : NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.15, alpha: 0.72)
            footprintNode.geometry = Self.makeRibbon(points: ringPts, halfWidth: 0.009, color: fpColor)

            if focusTrigger != lastFocusTrigger {
                lastFocusTrigger = focusTrigger
                if focusTrigger > 0 {
                    aimCamera(latDeg: obs.latitudeDeg * 0.65, lonDeg: obs.longitudeDeg, distance: 3.15)
                } else {
                    aimCamera(latDeg: station.latitude, lonDeg: station.longitude, distance: 3.15)
                }
            }
        } else {
            satNode.isHidden = true
            nadirNode.isHidden = true
            footprintNode.isHidden = true
        }
    }

    private func aimCamera(latDeg: Double, lonDeg: Double, distance: Float) {
        let pos = Self.latLonToXYZ(latDeg: latDeg, lonDeg: lonDeg, radius: distance)
        let targetNode = scnView?.pointOfView ?? cameraNode
        targetNode.simdPosition = pos
        targetNode.simdLook(at: .zero, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
    }

    /// Offscreen snapshot of the 3D globe for automated UI test screenshots.
    func renderSnapshot(scale: CGFloat = 2) -> CGImage? {
        guard let view = scnView else { return nil }
        let w = Int(max(1, view.bounds.width * scale))
        let h = Int(max(1, view.bounds.height * scale))
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = view.pointOfView ?? cameraNode
        let img = renderer.snapshot(atTime: 0, with: CGSize(width: w, height: h), antialiasingMode: .multisampling4X)
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: - Geometry Helpers

    static func latLonToXYZ(latDeg: Double, lonDeg: Double, radius: Float) -> SIMD3<Float> {
        let lat = Float(latDeg * .pi / 180)
        let lon = Float(lonDeg * .pi / 180)
        let cl = cos(lat)
        return SIMD3<Float>(
            radius * cl * sin(lon),
            radius * sin(lat),
            radius * cl * cos(lon)
        )
    }

    /// Custom UV sphere whose (u, v) matches `latLonToXYZ` exactly (`u = (lon+180)/360`, `v = (90-lat)/180`).
    private static func makeUVSphere(radius: Float, latSteps: Int, lonSteps: Int) -> SCNGeometry {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []

        for i in 0...latSteps {
            let v = Float(i) / Float(latSteps)
            let latDeg = 90.0 - Double(v) * 180.0
            for j in 0...lonSteps {
                let u = Float(j) / Float(lonSteps)
                let lonDeg = Double(u) * 360.0 - 180.0
                let n = latLonToXYZ(latDeg: latDeg, lonDeg: lonDeg, radius: 1.0)
                positions.append(n * radius)
                normals.append(n)
                uvs.append(SIMD2<Float>(u, v))
            }
        }
        let rowStride = UInt32(lonSteps + 1)
        for i in 0..<UInt32(latSteps) {
            for j in 0..<UInt32(lonSteps) {
                let a = i * rowStride + j
                let b = a + rowStride
                indices.append(contentsOf: [a, b, a + 1, a + 1, b, b + 1])
            }
        }

        let posSource = SCNGeometrySource(
            data: Data(bytes: positions, count: positions.count * MemoryLayout<SIMD3<Float>>.stride),
            semantic: .vertex, vectorCount: positions.count, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let normSource = SCNGeometrySource(
            data: Data(bytes: normals, count: normals.count * MemoryLayout<SIMD3<Float>>.stride),
            semantic: .normal, vectorCount: normals.count, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let uvSource = SCNGeometrySource(
            data: Data(bytes: uvs, count: uvs.count * MemoryLayout<SIMD2<Float>>.stride),
            semantic: .texcoord, vectorCount: uvs.count, usesFloatComponents: true,
            componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride
        )
        let element = SCNGeometryElement(
            data: Data(bytes: indices, count: indices.count * 4),
            primitiveType: .triangles, primitiveCount: indices.count / 3, bytesPerIndex: 4
        )
        return SCNGeometry(sources: [posSource, normSource, uvSource], elements: [element])
    }

    /// Builds a glowing double-sided 3D ribbon strip along `points`.
    private static func makeRibbon(points: [SIMD3<Float>], halfWidth: Float, color: NSColor) -> SCNGeometry {
        guard points.count >= 2 else { return SCNGeometry() }
        var verts: [SIMD3<Float>] = []
        verts.reserveCapacity(points.count * 2)

        for i in points.indices {
            let p = points[i]
            let prev = points[max(0, i - 1)]
            let next = points[min(points.count - 1, i + 1)]
            var tangent = next - prev
            if simd_length_squared(tangent) < 1e-10 { tangent = SIMD3<Float>(1, 0, 0) }
            tangent = simd_normalize(tangent)
            var radial = simd_length_squared(p) > 1e-6 ? simd_normalize(p) : SIMD3<Float>(0, 1, 0)
            if abs(simd_dot(tangent, radial)) > 0.98 { radial = SIMD3<Float>(1, 0, 0) }
            let side = simd_normalize(simd_cross(tangent, radial)) * halfWidth
            verts.append(p - side)
            verts.append(p + side)
        }

        var indices: [UInt32] = []
        for i in 0..<(points.count - 1) {
            let a = UInt32(i * 2)
            indices.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2])
        }

        let src = SCNGeometrySource(
            data: Data(bytes: verts, count: verts.count * MemoryLayout<SIMD3<Float>>.stride),
            semantic: .vertex, vectorCount: verts.count, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let elem = SCNGeometryElement(
            data: Data(bytes: indices, count: indices.count * 4),
            primitiveType: .triangles, primitiveCount: indices.count / 3, bytesPerIndex: 4
        )
        let geo = SCNGeometry(sources: [src], elements: [elem])
        let mat = SCNMaterial()
        mat.diffuse.contents = color
        mat.emission.contents = color
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        geo.materials = [mat]
        return geo
    }
}

// MARK: - Procedural Equirectangular World Map Texture (Zero external asset files!)

private enum EarthTexture {
    static let shared: NSImage = makeTexture(emissionOnly: false)
    static let emissionShared: NSImage = makeTexture(emissionOnly: true)

    /// Simplified world continent outlines `(lonDeg, latDeg)` for instant geographic orientation.
    private static let continents: [[(Double, Double)]] = [
        // Eurasia (including China, India, SE Asia, Europe)
        [(-9,37),(-9,43),(-2,44),(-5,48),(2,51),(8,54),(10,58),(5,60),(12,65),(20,70),(30,71),(42,68),(60,70),(75,73),
         (95,76),(115,74),(135,71),(160,69),(178,66),(162,59),(155,51),(142,53),(140,46),(135,43),(129,35),(126,37),
         (122,40),(118,39),(122,37),(121,31),(122,29),(119,25),(114,22),(109,20),(106,16),(109,12),(105,9),(103,2),
         (100,6),(98,16),(92,22),(88,22),(80,13),(77,8),(73,18),(68,24),(62,25),(56,27),(50,30),(48,29),(55,22),(59,20),
         (44,12),(42,16),(34,28),(35,32),(36,36),(27,37),(26,40),(23,38),(20,40),(15,38),(13,45),(8,44),(5,43),(0,39),(-5,36)],
        // Japan & Taiwan & Philippines & Indonesia islands
        [(130,31),(131,34),(136,35),(140,36),(141,41),(145,44),(141,45),(139,40),(135,36),(130,33)],
        [(120.2,22.0),(121.0,25.2),(122.0,24.8),(121.4,22.6)],
        [(109,18.2),(110.5,20.0),(111.1,19.6),(109.7,18.2)], // Hainan
        [(95,5),(104,-1),(106,-6),(99,-2)],
        [(109,1),(117,6),(118,1),(114,-3),(110,-2)],
        // Africa
        [(-17,15),(-13,28),(-6,35),(10,37),(12,33),(25,32),(33,31),(40,18),(51,12),(49,5),(41,-2),(40,-11),(35,-20),
         (32,-29),(26,-34),(18,-34),(15,-24),(12,-15),(13,-6),(9,4),(2,6),(-8,5),(-14,10)],
        // Australia
        [(114,-22),(122,-17),(131,-12),(136,-13),(142,-11),(146,-18),(153,-27),(150,-37),(141,-38),(135,-34),(129,-32),
         (116,-34),(114,-27)],
        // North America
        [(-166,65),(-160,71),(-140,70),(-125,70),(-95,72),(-80,65),(-64,60),(-55,52),(-66,44),(-70,41),(-75,36),(-81,31),
         (-81,25),(-83,29),(-90,29),(-97,26),(-96,19),(-89,21),(-87,18),(-83,10),(-79,9),(-85,11),(-92,15),(-105,20),
         (-112,30),(-117,32),(-122,37),(-124,46),(-130,54),(-140,60),(-152,60),(-162,56),(-166,60)],
        // South America
        [(-78,9),(-72,12),(-62,10),(-50,1),(-35,-6),(-38,-14),(-41,-22),(-48,-27),(-54,-34),(-63,-41),(-67,-50),(-69,-55),
         (-74,-52),(-73,-42),(-71,-30),(-70,-18),(-77,-12),(-81,-5),(-79,2)],
        // Greenland & UK
        [(-52,60),(-44,60),(-22,70),(-20,81),(-45,83),(-60,76),(-55,68)],
        [(-6,50),(-5,58),(-2,58),(1,52),(-2,50)],
    ]

    private static func makeTexture(emissionOnly: Bool) -> NSImage {
        let w = 1024, h = 512
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext

        // Note: in NSBitmapImageRep CGContext, y=0 is bottom (South Pole, v=1) and y=h is top (North Pole, v=0)!
        func pt(_ lon: Double, _ lat: Double) -> CGPoint {
            CGPoint(x: (lon + 180.0) / 360.0 * Double(w), y: (lat + 90.0) / 180.0 * Double(h))
        }

        if emissionOnly {
            ctx.setFillColor(CGColor(red: 0.01, green: 0.02, blue: 0.04, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        } else {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ocean = [
                CGColor(red: 0.04, green: 0.08, blue: 0.16, alpha: 1.0),
                CGColor(red: 0.06, green: 0.14, blue: 0.25, alpha: 1.0),
                CGColor(red: 0.04, green: 0.08, blue: 0.16, alpha: 1.0),
            ] as CFArray
            let grad = CGGradient(colorsSpace: cs, colors: ocean, locations: [0, 0.5, 1])!
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }

        // Graticule every 30°
        ctx.setStrokeColor(emissionOnly
            ? CGColor(red: 0.08, green: 0.18, blue: 0.28, alpha: 0.55)
            : CGColor(red: 0.25, green: 0.50, blue: 0.75, alpha: 0.22))
        ctx.setLineWidth(1.0)
        for lon in stride(from: -150, through: 180, by: 30) {
            ctx.move(to: pt(Double(lon), -85))
            ctx.addLine(to: pt(Double(lon), 85))
        }
        for lat in stride(from: -60, through: 60, by: 30) {
            ctx.move(to: pt(-180, Double(lat)))
            ctx.addLine(to: pt(180, Double(lat)))
        }
        ctx.strokePath()

        // Equator highlight
        ctx.setStrokeColor(CGColor(red: 0.30, green: 0.70, blue: 0.85, alpha: emissionOnly ? 0.45 : 0.38))
        ctx.setLineWidth(1.3)
        ctx.move(to: pt(-180, 0)); ctx.addLine(to: pt(180, 0)); ctx.strokePath()

        // Continents fill + glowing coastline
        for poly in continents {
            guard let first = poly.first else { continue }
            let path = CGMutablePath()
            path.move(to: pt(first.0, first.1))
            for p in poly.dropFirst() { path.addLine(to: pt(p.0, p.1)) }
            path.closeSubpath()

            ctx.addPath(path)
            if emissionOnly {
                ctx.setFillColor(CGColor(red: 0.04, green: 0.11, blue: 0.13, alpha: 1.0))
                ctx.setStrokeColor(CGColor(red: 0.28, green: 0.78, blue: 0.72, alpha: 0.75))
            } else {
                ctx.setFillColor(CGColor(red: 0.12, green: 0.27, blue: 0.26, alpha: 1.0))
                ctx.setStrokeColor(CGColor(red: 0.42, green: 0.92, blue: 0.82, alpha: 0.90))
            }
            ctx.setLineWidth(1.4)
            ctx.drawPath(using: .fillStroke)
        }

        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: w, height: h))
        image.addRepresentation(rep)
        return image
    }
}
