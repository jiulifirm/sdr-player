import AppKit
import CoreGraphics
import SceneKit
import SDRCore
import simd
import SwiftUI

/// NASA WorldWind-style 3D photorealistic globe:
/// - 4K NASA Blue Marble daytime satellite imagery
/// - 4K NASA Black Marble night-time city lights with real-time solar terminator & dusk scattering
/// - 2K global topographic bump relief + global ocean specular sun-glint mask
/// - Translucent global cloud shell + Rayleigh Fresnel atmospheric limb halo + 4K Milky Way starfield
/// - Multi-satellite 3D constellation, elevated 3D orbital ribbon, nadir beam & horizon footprint circle
struct GlobeView: NSViewRepresentable {
    let station: GroundStation
    let satellites: [SatelliteElement]
    let selectedSatelliteID: Int
    let simulatedDate: Date
    let showClouds: Bool
    let showAllSatellites: Bool
    let nightLightsBoost: Double
    let focusTrigger: Int
    var onSelectSatellite: ((SatelliteElement) -> Void)? = nil

    func makeCoordinator() -> GlobeCoordinator {
        GlobeCoordinator()
    }

    func makeNSView(context: Context) -> InteractiveSCNView {
        let view = InteractiveSCNView(frame: .zero)
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.cameraNode
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.autoenablesDefaultLighting = false
        view.backgroundColor = .black
        view.antialiasingMode = .multisampling4X
        let coord = context.coordinator
        view.onPickNode = { node in
            coord.handlePick(node: node)
        }
        coord.scnView = view
        view.coordinator = coord
        GlobeCoordinator.current = coord
        update(coord)
        return view
    }

    func updateNSView(_ nsView: InteractiveSCNView, context: Context) {
        let coord = context.coordinator
        nsView.coordinator = coord
        GlobeCoordinator.current = coord
        update(coord)
    }

    private func update(_ coord: GlobeCoordinator) {
        coord.onSelectSatellite = onSelectSatellite
        coord.update(
            station: station,
            satellites: satellites,
            selectedID: selectedSatelliteID,
            date: simulatedDate,
            showClouds: showClouds,
            showAllSatellites: showAllSatellites,
            nightBoost: Float(nightLightsBoost),
            focusTrigger: focusTrigger
        )
    }
}

/// Subclass of `SCNView` that distinguishes a quick click (satellite picking) from camera orbit drags.
final class InteractiveSCNView: SCNView {
    weak var coordinator: GlobeCoordinator?
    var onPickNode: ((SCNNode) -> Void)?
    private var downPoint: NSPoint = .zero

    override func mouseDown(with event: NSEvent) {
        downPoint = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let upPoint = convert(event.locationInWindow, from: nil)
        if hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y) < 5 {
            let hits = hitTest(upPoint, options: [.boundingBoxOnly: false, .searchMode: SCNHitTestSearchMode.all.rawValue])
            for hit in hits {
                if hit.node.name?.hasPrefix("sat-") == true {
                    onPickNode?(hit.node)
                    break
                }
            }
        }
    }
}

@MainActor
final class GlobeCoordinator {
    nonisolated(unsafe) static weak var current: GlobeCoordinator?

    let scene = SCNScene()
    let cameraNode = SCNNode()
    weak var scnView: SCNView?
    var onSelectSatellite: ((SatelliteElement) -> Void)?

    private let earthNode = SCNNode()
    private let earthMaterial = SCNMaterial()
    private let cloudNode = SCNNode()
    private let sunLightNode = SCNNode()
    private let stationNode = SCNNode()
    private let stationHaloNode = SCNNode()
    private let pastOrbitNode = SCNNode()
    private let futureOrbitNode = SCNNode()
    private let nadirNode = SCNNode()
    private let footprintNode = SCNNode()
    private let constellationRoot = SCNNode()

    private var satNodes: [Int: SCNNode] = [:]
    private var currentSatellites: [SatelliteElement] = []
    private var lastTrackKey = ""
    private var lastFocusTrigger = 0

    init() {
        setupScene()
    }

    private func setupScene() {
        // 1. 4K Milky Way deep-space sky panorama
        if let sky = EarthAssets.image("night_sky.png") {
            scene.background.contents = sky
            scene.background.intensity = 0.75
        } else {
            scene.background.contents = NSColor(calibratedRed: 0.01, green: 0.015, blue: 0.03, alpha: 1)
        }

        // 2. High-resolution Earth sphere (96 x 192 mesh for smooth horizon & bump tangents)
        earthNode.geometry = Self.makeUVSphere(radius: 1.0, latSteps: 96, lonSteps: 192)
        earthMaterial.lightingModel = .blinn
        earthMaterial.diffuse.contents = EarthAssets.image("earth_day.jpg") ?? NSColor.systemBlue
        earthMaterial.emission.contents = EarthAssets.image("earth_night.jpg") ?? NSColor.black
        earthMaterial.specular.contents = EarthAssets.image("earth_water.png") ?? NSColor(white: 0.25, alpha: 1)
        earthMaterial.ambientOcclusion.contents = EarthAssets.image("earth_bump.png") ?? NSColor.white
        earthMaterial.shininess = 32
        for prop in [earthMaterial.diffuse, earthMaterial.emission, earthMaterial.specular, earthMaterial.ambientOcclusion] {
            prop.wrapS = .repeat
            prop.wrapT = .clamp
            prop.mipFilter = .linear
            prop.minificationFilter = .linear
            prop.magnificationFilter = .linear
            prop.maxAnisotropy = 8
        }

        // Real-time astronomical solar terminator + topographic relief + city night lights + twilight Rayleigh band
        earthMaterial.shaderModifiers = [
            .surface: """
            #pragma arguments
            float sunX;
            float sunY;
            float sunZ;
            float nightBoost;

            #pragma body
            float elev = _surface.ambientOcclusion;
            _surface.ambientOcclusion = 1.0;
            float2 grad = float2(dfdx(elev), dfdy(elev));
            _surface.normal = normalize(_surface.normal + float3(-grad.x, grad.y, 0.0) * 2.2);

            float3 worldN = normalize((scn_frame.inverseViewTransform * float4(_surface.normal, 0.0)).xyz);
            float3 sunDir = normalize(float3(sunX, sunY, sunZ));
            float ndotl = dot(worldN, sunDir);
            float dayFactor = smoothstep(-0.14, 0.20, ndotl);
            float nightMask = smoothstep(0.08, -0.18, ndotl);
            float twilight = exp(-pow(ndotl / 0.095, 2.0)) * 0.34;
            float3 cities = _surface.emission.rgb * nightMask * nightBoost;
            float3 sunsetTint = float3(1.0, 0.40, 0.12) * twilight * (_surface.diffuse.rgb + 0.15);
            _surface.emission.rgb = cities + sunsetTint;
            _surface.diffuse.rgb = _surface.diffuse.rgb * mix(0.20, 1.06, dayFactor);
            _surface.specular.rgb *= smoothstep(0.0, 0.25, ndotl) * 0.65;
            """
        ]
        earthMaterial.setValue(NSNumber(value: Float(0.5)), forKey: "sunX")
        earthMaterial.setValue(NSNumber(value: Float(0.2)), forKey: "sunY")
        earthMaterial.setValue(NSNumber(value: Float(0.8)), forKey: "sunZ")
        earthMaterial.setValue(NSNumber(value: Float(1.45)), forKey: "nightBoost")
        earthNode.geometry?.materials = [earthMaterial]
        scene.rootNode.addChildNode(earthNode)

        // 3. Global cloud layer shell
        cloudNode.geometry = Self.makeUVSphere(radius: 1.008, latSteps: 64, lonSteps: 128)
        let cloudMat = SCNMaterial()
        if let clouds = EarthAssets.image("earth_clouds.png") {
            cloudMat.diffuse.contents = clouds
            cloudMat.transparent.contents = clouds
            cloudMat.transparencyMode = .aOne
            cloudMat.transparency = 0.72
            cloudMat.diffuse.wrapS = .repeat
            cloudMat.diffuse.mipFilter = .linear
            cloudMat.transparent.wrapS = .repeat
            cloudMat.transparent.mipFilter = .linear
        } else {
            cloudMat.diffuse.contents = NSColor.clear
        }
        cloudMat.writesToDepthBuffer = false
        cloudNode.geometry?.materials = [cloudMat]
        cloudNode.renderingOrder = 2
        scene.rootNode.addChildNode(cloudNode)

        // 4. Rayleigh Fresnel atmospheric limb halo
        let atmoNode = SCNNode(geometry: Self.makeUVSphere(radius: 1.028, latSteps: 48, lonSteps: 96))
        let atmoMat = SCNMaterial()
        atmoMat.lightingModel = .constant
        atmoMat.diffuse.contents = NSColor.clear
        atmoMat.blendMode = .add
        atmoMat.writesToDepthBuffer = false
        atmoMat.shaderModifiers = [
            .surface: """
            #pragma body
            float rim = 1.0 - saturate(dot(normalize(_surface.view), normalize(_surface.normal)));
            float glow = pow(rim, 3.4) * 0.88;
            _surface.diffuse = float4(0.0);
            _surface.emission = float4(float3(0.26, 0.62, 1.0) * glow, glow);
            """
        ]
        atmoNode.geometry?.materials = [atmoMat]
        atmoNode.renderingOrder = 3
        scene.rootNode.addChildNode(atmoNode)

        // 5. Ground station beacon (emerald core + ring)
        let stCore = SCNSphere(radius: 0.009)
        let stMat = SCNMaterial()
        stMat.lightingModel = .constant
        stMat.diffuse.contents = NSColor(calibratedRed: 0.25, green: 1.0, blue: 0.65, alpha: 1)
        stCore.materials = [stMat]
        stationNode.geometry = stCore
        stationNode.renderingOrder = 5
        scene.rootNode.addChildNode(stationNode)
        stationHaloNode.renderingOrder = 5
        scene.rootNode.addChildNode(stationHaloNode)

        // 6. Orbit & constellation nodes
        pastOrbitNode.renderingOrder = 4
        futureOrbitNode.renderingOrder = 4
        nadirNode.renderingOrder = 4
        footprintNode.renderingOrder = 4
        scene.rootNode.addChildNode(pastOrbitNode)
        scene.rootNode.addChildNode(futureOrbitNode)
        scene.rootNode.addChildNode(nadirNode)
        scene.rootNode.addChildNode(footprintNode)
        scene.rootNode.addChildNode(constellationRoot)

        // 7. Sun directional light + subtle ambient sky fill
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 220
        ambient.light?.color = NSColor(calibratedRed: 0.68, green: 0.78, blue: 1.0, alpha: 1.0)
        scene.rootNode.addChildNode(ambient)

        sunLightNode.light = SCNLight()
        sunLightNode.light?.type = .directional
        sunLightNode.light?.intensity = 1_150
        sunLightNode.light?.color = NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.94, alpha: 1.0)
        scene.rootNode.addChildNode(sunLightNode)

        // 8. Camera initially framing East Asia / China with full atmospheric limb visible
        let cam = SCNCamera()
        cam.fieldOfView = 40
        cam.zNear = 0.04
        cam.zFar = 30
        cameraNode.camera = cam
        aimCamera(latDeg: 30, lonDeg: 112, distance: 3.25)
        scene.rootNode.addChildNode(cameraNode)
    }

    func handlePick(node: SCNNode) {
        guard let name = node.name, name.hasPrefix("sat-"),
              let id = Int(name.dropFirst(4)),
              let sat = currentSatellites.first(where: { $0.noradID == id }) else { return }
        onSelectSatellite?(sat)
    }

    func update(
        station: GroundStation,
        satellites: [SatelliteElement],
        selectedID: Int,
        date: Date,
        showClouds: Bool,
        showAllSatellites: Bool,
        nightBoost: Float,
        focusTrigger: Int
    ) {
        currentSatellites = satellites
        cloudNode.isHidden = !showClouds

        // 1. Update astronomical Sun direction & shader uniforms
        let subsolar = SatellitePropagator.subsolarPoint(at: date)
        let sunDir = Self.latLonToXYZ(latDeg: subsolar.latitudeDeg, lonDeg: subsolar.longitudeDeg, radius: 1.0)
        sunLightNode.simdPosition = sunDir * 8.0
        sunLightNode.simdLook(at: .zero, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        earthMaterial.setValue(NSNumber(value: sunDir.x), forKey: "sunX")
        earthMaterial.setValue(NSNumber(value: sunDir.y), forKey: "sunY")
        earthMaterial.setValue(NSNumber(value: sunDir.z), forKey: "sunZ")
        earthMaterial.setValue(NSNumber(value: nightBoost), forKey: "nightBoost")

        // 2. Ground station beacon + compact surface target reticle
        stationNode.simdPosition = Self.latLonToXYZ(latDeg: station.latitude, lonDeg: station.longitude, radius: 1.005)
        let stRing = SatellitePropagator.footprintCircle(latitudeDeg: station.latitude, longitudeDeg: station.longitude, altitudeKm: 0.6, segments: 28)
            .map { Self.latLonToXYZ(latDeg: $0.0, lonDeg: $0.1, radius: 1.003) }
        stationHaloNode.geometry = Self.makeRibbon(
            points: stRing, halfWidth: 0.0026,
            color: NSColor(calibratedRed: 0.25, green: 1.0, blue: 0.65, alpha: 0.90)
        )

        // 3. Multi-satellite constellation markers
        let visibleSats = showAllSatellites ? satellites : satellites.filter { $0.noradID == selectedID }
        let activeIDs = Set(visibleSats.map(\.noradID))
        for (id, node) in satNodes where !activeIDs.contains(id) {
            node.removeFromParentNode()
            satNodes.removeValue(forKey: id)
        }

        var selectedObs: SatelliteObservation?
        var selectedSat: SatelliteElement?

        for sat in visibleSats {
            guard let obs = SatellitePropagator.observe(sat, from: station, at: date) else { continue }
            let isSelected = sat.noradID == selectedID
            if isSelected {
                selectedObs = obs
                selectedSat = sat
            }
            let r = Float(1.0 + max(120, obs.altitudeKm) / 6_378.135)
            let pos = Self.latLonToXYZ(latDeg: obs.latitudeDeg, lonDeg: obs.longitudeDeg, radius: r)

            let node: SCNNode
            if let existing = satNodes[sat.noradID] {
                node = existing
            } else {
                node = SCNNode()
                node.name = "sat-\(sat.noradID)"
                node.renderingOrder = 6
                constellationRoot.addChildNode(node)
                satNodes[sat.noradID] = node
            }
            let radius: CGFloat = isSelected ? 0.022 : 0.013
            let sphere = SCNSphere(radius: radius)
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = isSelected
                ? NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.15, alpha: 1.0)
                : NSColor(calibratedRed: 0.45, green: 0.88, blue: 1.0, alpha: 0.92)
            sphere.materials = [mat]
            node.geometry = sphere
            node.simdPosition = pos
        }

        // 4. Selected satellite 3D orbit ribbon (past tail + future trajectory), nadir beam & horizon footprint
        if let sat = selectedSat, let obs = selectedObs {
            nadirNode.isHidden = false
            footprintNode.isHidden = false
            pastOrbitNode.isHidden = false
            futureOrbitNode.isHidden = false

            let timeBucket = Int(date.timeIntervalSince1970 / 20)
            let key = "\(sat.noradID)-\(timeBucket)"
            if key != lastTrackKey {
                lastTrackKey = key
                let pastPts = SatellitePropagator.orbitTrack(for: sat, around: date, pastMinutes: 25, futureMinutes: 0, samples: 28)
                    .map { Self.latLonToXYZ(latDeg: $0.latitudeDeg, lonDeg: $0.longitudeDeg, radius: Float(1.0 + max(120, $0.altitudeKm) / 6_378.135)) }
                let futurePts = SatellitePropagator.orbitTrack(for: sat, around: date, pastMinutes: 0, futureMinutes: 92, samples: 84)
                    .map { Self.latLonToXYZ(latDeg: $0.latitudeDeg, lonDeg: $0.longitudeDeg, radius: Float(1.0 + max(120, $0.altitudeKm) / 6_378.135)) }

                pastOrbitNode.geometry = Self.makeRibbon(
                    points: pastPts, halfWidth: 0.0035,
                    color: NSColor(calibratedRed: 0.35, green: 0.75, blue: 1.0, alpha: 0.40)
                )
                futureOrbitNode.geometry = Self.makeRibbon(
                    points: futurePts, halfWidth: 0.0055,
                    color: NSColor(calibratedRed: 0.35, green: 0.92, blue: 1.0, alpha: 0.92)
                )
            }

            let satRadius = Float(1.0 + max(120, obs.altitudeKm) / 6_378.135)
            let satPos = Self.latLonToXYZ(latDeg: obs.latitudeDeg, lonDeg: obs.longitudeDeg, radius: satRadius)
            let subPos = Self.latLonToXYZ(latDeg: obs.latitudeDeg, lonDeg: obs.longitudeDeg, radius: 1.002)
            nadirNode.geometry = Self.makeRibbon(
                points: [subPos, satPos], halfWidth: 0.0035,
                color: NSColor(calibratedRed: 1.0, green: 0.65, blue: 0.15, alpha: 0.90)
            )

            let ringPts = SatellitePropagator.footprintCircle(
                latitudeDeg: obs.latitudeDeg, longitudeDeg: obs.longitudeDeg, altitudeKm: obs.altitudeKm, segments: 72
            ).map { Self.latLonToXYZ(latDeg: $0.0, lonDeg: $0.1, radius: 1.004) }
            let overhead = obs.elevationDeg >= 0
            let fpColor = overhead
                ? NSColor(calibratedRed: 0.30, green: 1.0, blue: 0.68, alpha: 0.95)
                : NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.18, alpha: 0.82)
            footprintNode.geometry = Self.makeRibbon(points: ringPts, halfWidth: 0.005, color: fpColor)

            if focusTrigger != lastFocusTrigger {
                lastFocusTrigger = focusTrigger
                if focusTrigger > 0 {
                    aimCamera(latDeg: obs.latitudeDeg * 0.75, lonDeg: obs.longitudeDeg, distance: 3.25)
                } else if focusTrigger < 0 {
                    aimCamera(latDeg: station.latitude * 0.75, lonDeg: station.longitude, distance: 3.15)
                }
            }
        } else {
            nadirNode.isHidden = true
            footprintNode.isHidden = true
            pastOrbitNode.isHidden = true
            futureOrbitNode.isHidden = true
        }
    }

    private func aimCamera(latDeg: Double, lonDeg: Double, distance: Float) {
        let pos = Self.latLonToXYZ(latDeg: latDeg, lonDeg: lonDeg, radius: distance)
        let targetNode = scnView?.pointOfView ?? cameraNode
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.45
        targetNode.simdPosition = pos
        targetNode.simdLook(at: .zero, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        SCNTransaction.commit()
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

    // MARK: - Geometry Builders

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

    private static func makeUVSphere(radius: Float, latSteps: Int, lonSteps: Int) -> SCNGeometry {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []

        positions.reserveCapacity((latSteps + 1) * (lonSteps + 1))
        normals.reserveCapacity((latSteps + 1) * (lonSteps + 1))
        uvs.reserveCapacity((latSteps + 1) * (lonSteps + 1))

        for i in 0...latSteps {
            let v = Float(i) / Float(latSteps) // Metal/SceneKit top-left texture origin: v=0 North Pole (+90°), v=1 South Pole (-90°)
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
        mat.lightingModel = .constant
        mat.diffuse.contents = color
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        geo.materials = [mat]
        return geo
    }
}

// MARK: - Bundled NASA Texture Locator

enum EarthAssets {
    private static var cache: [String: NSImage] = [:]

    static func image(_ filename: String) -> NSImage? {
        if let cached = cache[filename] { return cached }
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("Earth/\(filename)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Earth/\(filename)"),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("../../Resources/Earth/\(filename)"),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("../../../Resources/Earth/\(filename)"),
        ]
        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let img = NSImage(contentsOf: url) {
                cache[filename] = img
                return img
            }
        }
        return nil
    }
}
