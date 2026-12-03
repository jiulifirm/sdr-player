import MetalKit
import SDRCore
import SwiftUI

struct WaterfallParams: Equatable {
    var binStart: Float = 0
    var binEnd: Float = 1
    var minDb: Float = -100
    var maxDb: Float = -20
    var palette: Palette = .classic
}

/// GPU waterfall: each spectrum frame becomes one row of a ring-buffer texture;
/// the fragment shader colour-maps it and max-pools bins when zoomed out.
struct WaterfallView: NSViewRepresentable {
    let store: SpectrumStore
    var params: WaterfallParams

    func makeCoordinator() -> WaterfallRenderer {
        WaterfallRenderer(store: store)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0.02, alpha: 1)
        view.preferredFramesPerSecond = 30
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.framebufferOnly = true
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.params = params
    }
}

final class WaterfallRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let store: SpectrumStore
    private var texture: MTLTexture?
    private var paletteTexture: MTLTexture?
    private var paletteKind: Palette?
    private var textureWidth = 0
    private let textureHeight = 1400
    private var writeRow = 0
    var params = WaterfallParams()

    struct Uniforms {
        var writeRow: UInt32
        var texHeight: UInt32
        var texWidth: UInt32
        var binStart: Float
        var binEnd: Float
        var minDb: Float
        var maxDb: Float
        var viewWidth: Float
        var viewHeight: Float
    }

    init(store: SpectrumStore) {
        self.store = store
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fatalError("Metal is not available")
        }
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "wf_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "wf_fragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            fatalError("Waterfall shader failed: \(error)")
        }
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// Most recently created renderer (used by the debug `--snapshot` option).
    nonisolated(unsafe) static weak var current: WaterfallRenderer?
    private var lastViewSize = CGSize(width: 1, height: 1)

    /// Renders the current waterfall into an image (Metal layers are not captured by `cacheDisplay`).
    func renderImage(scale: CGFloat) -> CGImage? {
        guard let texture, let paletteTexture else { return nil }
        let width = Int(lastViewSize.width * scale), height = Int(lastViewSize.height * scale)
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor), let commands = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uniforms = Uniforms(writeRow: UInt32(writeRow), texHeight: UInt32(textureHeight), texWidth: UInt32(textureWidth),
                                binStart: params.binStart, binEnd: params.binEnd, minDb: params.minDb,
                                maxDb: max(params.maxDb, params.minDb + 1), viewWidth: Float(width), viewHeight: Float(lastViewSize.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentTexture(paletteTexture, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    func draw(in view: MTKView) {
        WaterfallRenderer.current = self
        lastViewSize = view.bounds.size
        let rows = store.takeRows()
        for row in rows { append(row) }
        updatePaletteIfNeeded()

        guard let texture, let paletteTexture,
              let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            if let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
               let commands = queue.makeCommandBuffer(),
               let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                encoder.endEncoding()
                commands.present(drawable)
                commands.commit()
            }
            return
        }

        var uniforms = Uniforms(
            writeRow: UInt32(writeRow),
            texHeight: UInt32(textureHeight),
            texWidth: UInt32(textureWidth),
            binStart: params.binStart,
            binEnd: params.binEnd,
            minDb: params.minDb,
            maxDb: max(params.maxDb, params.minDb + 1),
            viewWidth: Float(view.drawableSize.width),
            viewHeight: Float(view.bounds.height)
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentTexture(paletteTexture, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    private func append(_ row: [Float]) {
        if texture == nil || textureWidth != row.count {
            makeTexture(width: row.count)
        }
        guard let texture else { return }
        writeRow = (writeRow + 1) % textureHeight
        row.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, writeRow, textureWidth, 1),
                            mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: textureWidth * 4)
        }
    }

    private func makeTexture(width: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: width, height: textureHeight, mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: descriptor) else { return }
        let blank = [Float](repeating: -200, count: width * textureHeight)
        blank.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, width, textureHeight), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: width * 4)
        }
        texture = tex
        textureWidth = width
        writeRow = 0
    }

    private func updatePaletteIfNeeded() {
        guard paletteKind != params.palette else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 256, height: 1, mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: descriptor) else { return }
        let bytes = Colormap.rgba(params.palette)
        bytes.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: 256 * 4)
        }
        paletteTexture = tex
        paletteKind = params.palette
    }

    // Compiled at runtime so the project builds with the Command Line Tools (no Xcode `metal` compiler).
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 pos [[position]]; float2 uv; };

    struct Uniforms {
        uint writeRow; uint texHeight; uint texWidth;
        float binStart; float binEnd; float minDb; float maxDb;
        float viewWidth; float viewHeight;
    };

    vertex VOut wf_vertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        VOut o;
        o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    fragment float4 wf_fragment(VOut in [[stage_in]],
                                constant Uniforms& u [[buffer(0)]],
                                texture2d<float, access::read> wf [[texture(0)]],
                                texture2d<float, access::read> pal [[texture(1)]]) {
        float rowsBack = floor(in.uv.y * u.viewHeight);
        if (rowsBack >= float(u.texHeight)) { return float4(0.0, 0.0, 0.02, 1.0); }
        int h = int(u.texHeight);
        int row = (int(u.writeRow) - int(rowsBack)) % h;
        if (row < 0) { row += h; }

        float width = float(u.texWidth);
        float span = (u.binEnd - u.binStart) * width;
        float b0 = u.binStart * width + in.uv.x * span;
        float binsPerPixel = span / max(u.viewWidth, 1.0);
        int first = int(floor(b0));
        int count = clamp(int(ceil(binsPerPixel)), 1, 32);
        float v = -1e9;
        for (int i = 0; i < count; i++) {
            int b = clamp(first + i, 0, int(u.texWidth) - 1);
            v = max(v, wf.read(uint2(uint(b), uint(row))).r);
        }
        float t = clamp((v - u.minDb) / (u.maxDb - u.minDb), 0.0, 1.0);
        return pal.read(uint2(uint(t * 255.0), 0));
    }
    """
}
