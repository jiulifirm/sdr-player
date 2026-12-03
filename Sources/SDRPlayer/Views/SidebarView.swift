import SDRCore
import SwiftUI

struct SidebarView: View {
    @Environment(RadioController.self) private var radio
    @ViewState private var expanded: Set<String> = ["broadcast", "amateur", "satellite", "bookmarks"]

    var body: some View {
        List {
            Section(isExpanded: binding("bookmarks")) {
                if radio.bookmarks.isEmpty {
                    Text("按 ⌘D 收藏当前频率")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(radio.bookmarks) { bookmark in
                    Button {
                        radio.apply(bookmark: bookmark)
                    } label: {
                        HStack {
                            Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                            Text(bookmark.name).lineLimit(1)
                            Spacer()
                            Text(bookmark.mode.rawValue).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("删除书签", role: .destructive) {
                            radio.bookmarks.removeAll { $0.id == bookmark.id }
                        }
                    }
                }
            } header: {
                HStack {
                    Label("我的书签", systemImage: "star")
                    Spacer()
                    Button { radio.addBookmark() } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .help("收藏当前频率 (⌘D)")
                }
            }

            ForEach(BandPlan.groups) { group in
                Section(isExpanded: binding(group.id)) {
                    ForEach(group.bands) { band in
                        BandRow(band: band, color: Theme.color(for: group.category),
                                showKind: group.category == .satellite || band.kind != .voice,
                                active: radio.currentBand?.id == band.id)
                            .contentShape(Rectangle())
                            .onTapGesture { radio.apply(band: band) }
                        ForEach(band.channels) { channel in
                            HStack(spacing: 6) {
                                Image(systemName: channel.kind.symbol)
                                    .font(.caption2)
                                    .foregroundStyle(SignalKindBadge(kind: channel.kind).color)
                                    .frame(width: 12)
                                Text(channel.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if group.category == .satellite || channel.kind != .voice {
                                    SignalKindBadge(kind: channel.kind)
                                }
                            }
                            .padding(.leading, 12)
                            .contentShape(Rectangle())
                            .onTapGesture { radio.apply(channel: channel, in: band) }
                        }
                    }
                } header: {
                    Label(group.name, systemImage: group.symbol)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { isOn in
                if isOn { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }
}

private struct BandRow: View {
    let band: BandPreset
    let color: Color
    let showKind: Bool
    let active: Bool

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 4, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(band.name)
                    .font(.system(size: 13, weight: active ? .semibold : .regular))
                    .lineLimit(1)
                Text(rangeText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            if showKind {
                SignalKindBadge(kind: band.kind)
            } else {
                Text(band.mode.rawValue)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(color.opacity(0.25)))
            }
        }
        .padding(.vertical, 1)
        .background(active ? Theme.accent.opacity(0.12) : Color.clear)
    }

    private var rangeText: String {
        if band.high < 30e6 && band.high - band.low < 3e6 && band.low < 2e6 {
            return String(format: "%.0f–%.0f kHz", band.low / 1e3, band.high / 1e3)
        }
        return String(format: "%.3f–%.3f MHz", band.low / 1e6, band.high / 1e6)
    }
}
