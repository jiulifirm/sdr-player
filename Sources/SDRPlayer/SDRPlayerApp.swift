import AppKit
import SDRCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare SwiftPM executable (not from a .app bundle).
        NSApp.setActivationPolicy(.regular)
        if !CommandLine.arguments.contains("--ui-test") {
            NSApp.activate(ignoringOtherApps: true)
        }
        if CommandLine.arguments.contains("--muted") {
            RadioController.shared.muted = true
        }
        if CommandLine.arguments.contains("--autostart") {
            RadioController.shared.start()
        }
        // Debug: `--snapshot <path.png>` saves a PNG of the main window after 6 seconds.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
            let url = URL(fileURLWithPath: args[i + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { WindowSnapshot.save(to: url) }
        }
        // Automated UI test: `--ui-test <folder>`.
        if let i = args.firstIndex(of: "--ui-test"), args.count > i + 1 {
            let runner = UITestRunner(folder: URL(fileURLWithPath: args[i + 1]))
            Task { await runner.run() }
        }
        // Autonomous satellite pass watchdog: `--watch-passes <report.md> [--hours 15]`.
        if let i = args.firstIndex(of: "--watch-passes"), args.count > i + 1 {
            let reportURL = URL(fileURLWithPath: args[i + 1])
            var hours = 15.0
            if let hi = args.firstIndex(of: "--hours"), args.count > hi + 1, let parsed = Double(args[hi + 1]) {
                hours = parsed
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let rc = RadioController.shared
                if let wuhu = GroundStation.presets.first(where: { $0.name == "芜湖" }) {
                    rc.setGroundStation(wuhu)
                }
                rc.watchdog?.start(hours: hours, reportURL: reportURL, muteSpeaker: true)
            }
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
            Button("向后搜下一台") { radio.seekNext() }
                .keyboardShortcut("]", modifiers: .command)
            Button("向前搜上一台") { radio.seekPrevious() }
                .keyboardShortcut("[", modifiers: .command)
            Button(radio.scanState.isActive ? "停止频段巡航" : "频段巡航扫描") { radio.toggleScanPatrol() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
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
