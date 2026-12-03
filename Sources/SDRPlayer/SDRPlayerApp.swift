import AppKit
import SDRCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare SwiftPM executable (not from a .app bundle).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if CommandLine.arguments.contains("--autostart") {
            RadioController.shared.start()
        }
        // Debug: `--snapshot <path.png>` saves a PNG of the main window after 6 seconds.
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 {
            let path = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                Self.snapshot(to: URL(fileURLWithPath: path))
            }
        }
    }

    private static func findMetalView(in view: NSView) -> NSView? {
        if String(describing: type(of: view)).contains("MTKView") { return view }
        for sub in view.subviews { if let found = findMetalView(in: sub) { return found } }
        return nil
    }

    private static func snapshot(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Metal layers are not captured by cacheDisplay; composite an offscreen render of the waterfall.
        if let mtk = Self.findMetalView(in: view), let image = WaterfallRenderer.current?.renderImage(scale: 2),
           let context = NSGraphicsContext(bitmapImageRep: rep) {
            let frame = mtk.convert(mtk.bounds, to: view)
            let flipped = view.isFlipped ? NSRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height) : frame
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.draw(image, in: flipped)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        RadioController.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SDRPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let radio = RadioController.shared

    var body: some Scene {
        WindowGroup("SDR Player") {
            ContentView()
                .environment(radio)
                .frame(minWidth: 1100, minHeight: 680)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            RadioCommands(radio: radio)
        }
    }
}

struct RadioCommands: Commands {
    let radio: RadioController

    var body: some Commands {
        CommandMenu("收音机") {
            Button("开始 / 停止") { radio.toggleRunning() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            Button("频率 +1 步进") { radio.nudge(1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Button("频率 −1 步进") { radio.nudge(-1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Divider()
            ForEach(Array(DemodMode.allCases.enumerated()), id: \.element) { index, mode in
                Button("\(mode.rawValue) \(mode.title)") { radio.mode = mode }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Divider()
            Button("放大频谱") { radio.setZoom(radio.zoom * 2) }
                .keyboardShortcut("=", modifiers: .command)
            Button("缩小频谱") { radio.setZoom(radio.zoom / 2) }
                .keyboardShortcut("-", modifiers: .command)
            Divider()
            Button("收藏当前频率") { radio.addBookmark() }
                .keyboardShortcut("d", modifiers: .command)
            Button("录制音频") { radio.toggleAudioRecording() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("静音") { radio.muted.toggle() }
                .keyboardShortcut("m", modifiers: .command)
        }
    }
}
