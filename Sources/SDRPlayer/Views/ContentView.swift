import SDRCore
import SwiftUI

enum Theme {
    static let background = Color(red: 0.07, green: 0.08, blue: 0.10)
    static let panel = Color(red: 0.10, green: 0.11, blue: 0.14)
    static let display = Color(red: 0.03, green: 0.05, blue: 0.06)
    static let accent = Color(red: 1.00, green: 0.62, blue: 0.15)
    static let lcd = Color(red: 0.45, green: 0.95, blue: 0.80)
    static let spectrumLine = Color(red: 0.55, green: 0.85, blue: 1.0)
    static let grid = Color.white.opacity(0.08)

    static func color(for category: BandCategory) -> Color {
        switch category {
        case .broadcast: return Color(red: 0.30, green: 0.60, blue: 1.00)
        case .time: return Color(red: 0.70, green: 0.70, blue: 0.70)
        case .aviation: return Color(red: 0.40, green: 0.85, blue: 0.95)
        case .marine: return Color(red: 0.20, green: 0.70, blue: 0.60)
        case .amateur: return Color(red: 1.00, green: 0.55, blue: 0.20)
        case .satellite: return Color(red: 0.75, green: 0.50, blue: 1.00)
        case .publicUse: return Color(red: 0.95, green: 0.80, blue: 0.30)
        }
    }
}

struct ContentView: View {
    @Environment(RadioController.self) private var radio

    var body: some View {
        @Bindable var radio = radio
        VStack(spacing: 0) {
            TopBar()
            Divider()
            HStack(spacing: 0) {
                if radio.showSidebar {
                    SidebarView()
                        .frame(width: 240)
                    Divider()
                }
                switch radio.workspaceLayout {
                case .waterfall:
                    SpectrumWaterfallView()
                        .frame(minWidth: 480)
                case .splitEarth:
                    VSplitView {
                        EarthStageView()
                            .frame(minHeight: 260)
                        SpectrumWaterfallView()
                            .frame(minHeight: 220)
                    }
                    .frame(minWidth: 480)
                case .fullEarth:
                    EarthStageView()
                        .frame(minWidth: 480)
                }
                if radio.showInspector {
                    Divider()
                    InspectorView()
                        .frame(width: 332)
                }
            }
            Divider()
            StatusBar()
        }
        .background(Theme.background)
        .alert("提示", isPresented: Binding(
            get: { radio.errorMessage != nil },
            set: { if !$0 { radio.errorMessage = nil } }
        )) {
            Button("好") { radio.errorMessage = nil }
        } message: {
            Text(radio.errorMessage ?? "")
        }
    }
}
