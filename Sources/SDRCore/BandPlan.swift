import Foundation

public struct ChannelPreset: Identifiable, Hashable, Sendable {
    public let name: String
    public let frequency: Double
    public let mode: DemodMode?
    public let bandwidth: Double?

    public var id: String { "\(name)-\(frequency)" }

    public init(_ name: String, _ frequency: Double, mode: DemodMode? = nil, bandwidth: Double? = nil) {
        self.name = name
        self.frequency = frequency
        self.mode = mode
        self.bandwidth = bandwidth
    }
}

public struct BandPreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let low: Double
    public let high: Double
    public let defaultFrequency: Double
    public let mode: DemodMode
    public let bandwidth: Double
    public let step: Double
    public let channels: [ChannelPreset]

    public init(
        _ id: String, _ name: String, low: Double, high: Double, default defaultFrequency: Double? = nil,
        mode: DemodMode, bandwidth: Double? = nil, step: Double? = nil, channels: [ChannelPreset] = []
    ) {
        self.id = id
        self.name = name
        self.low = low
        self.high = high
        self.defaultFrequency = defaultFrequency ?? (low + high) / 2
        self.mode = mode
        self.bandwidth = bandwidth ?? mode.defaultBandwidth
        self.step = step ?? mode.defaultStep
        self.channels = channels
    }

    public func contains(_ frequency: Double) -> Bool { frequency >= low && frequency <= high }
}

public enum BandCategory: String, CaseIterable, Sendable {
    case broadcast, time, aviation, marine, amateur, satellite, publicUse
}

public struct BandGroup: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let symbol: String
    public let category: BandCategory
    public let bands: [BandPreset]
}

private let kHz = 1_000.0
private let MHz = 1_000_000.0

/// Band plan for China (ITU Region 3), limited to what an RTL-SDR Blog V4 can receive (0.5–1766 MHz).
public enum BandPlan {
    public static let groups: [BandGroup] = [
        BandGroup(id: "broadcast", name: "广播", symbol: "radio", category: .broadcast, bands: [
            BandPreset("mw", "中波 MW", low: 531 * kHz, high: 1602 * kHz, default: 639 * kHz,
                       mode: .am, bandwidth: 9 * kHz, step: 9 * kHz),
            BandPreset("sw120", "短波 120m", low: 2.300 * MHz, high: 2.495 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw90", "短波 90m", low: 3.200 * MHz, high: 3.400 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw75", "短波 75m", low: 3.900 * MHz, high: 4.000 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw60", "短波 60m", low: 4.750 * MHz, high: 5.060 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw49", "短波 49m", low: 5.900 * MHz, high: 6.200 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw41", "短波 41m", low: 7.200 * MHz, high: 7.450 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw31", "短波 31m", low: 9.400 * MHz, high: 9.900 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw25", "短波 25m", low: 11.600 * MHz, high: 12.100 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw22", "短波 22m", low: 13.570 * MHz, high: 13.870 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw19", "短波 19m", low: 15.100 * MHz, high: 15.800 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw16", "短波 16m", low: 17.480 * MHz, high: 17.900 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw13", "短波 13m", low: 21.450 * MHz, high: 21.850 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("sw11", "短波 11m", low: 25.670 * MHz, high: 26.100 * MHz, mode: .am, bandwidth: 8 * kHz, step: 5 * kHz),
            BandPreset("fm", "调频 FM", low: 87 * MHz, high: 108 * MHz, default: 98.2 * MHz,
                       mode: .wfm, bandwidth: 200 * kHz, step: 100 * kHz),
        ]),
        BandGroup(id: "time", name: "授时", symbol: "clock", category: .time, bands: [
            BandPreset("bpm", "BPM 短波授时", low: 2.5 * MHz, high: 15 * MHz, default: 10 * MHz,
                       mode: .am, bandwidth: 6 * kHz, step: 5 * kHz, channels: [
                           ChannelPreset("BPM 2.5 MHz", 2.5 * MHz),
                           ChannelPreset("BPM 5 MHz", 5 * MHz),
                           ChannelPreset("BPM 10 MHz", 10 * MHz),
                           ChannelPreset("BPM 15 MHz", 15 * MHz),
                       ]),
        ]),
        BandGroup(id: "aviation", name: "航空", symbol: "airplane", category: .aviation, bands: [
            BandPreset("nav", "航空导航 VOR/ILS", low: 108 * MHz, high: 117.975 * MHz, default: 113 * MHz,
                       mode: .am, bandwidth: 8 * kHz, step: 50 * kHz),
            BandPreset("air", "民航甚高频", low: 118 * MHz, high: 137 * MHz, default: 121.5 * MHz,
                       mode: .am, bandwidth: 8 * kHz, step: 25 * kHz, channels: [
                           ChannelPreset("国际应急 121.5", 121.5 * MHz),
                       ]),
            BandPreset("adsb", "ADS-B 1090", low: 1088 * MHz, high: 1092 * MHz, default: 1090 * MHz,
                       mode: .am, bandwidth: 20 * kHz, step: 100 * kHz),
        ]),
        BandGroup(id: "marine", name: "航海", symbol: "ferry", category: .marine, bands: [
            BandPreset("marine", "海事甚高频", low: 156 * MHz, high: 162.025 * MHz, default: 156.8 * MHz,
                       mode: .nfm, bandwidth: 16 * kHz, step: 25 * kHz, channels: [
                           ChannelPreset("16 频道 遇险呼叫", 156.8 * MHz),
                           ChannelPreset("AIS 1", 161.975 * MHz),
                           ChannelPreset("AIS 2", 162.025 * MHz),
                       ]),
        ]),
        BandGroup(id: "amateur", name: "业余无线电", symbol: "antenna.radiowaves.left.and.right", category: .amateur, bands: [
            BandPreset("ham160", "160m", low: 1.800 * MHz, high: 2.000 * MHz, default: 1.840 * MHz, mode: .lsb),
            BandPreset("ham80", "80m", low: 3.500 * MHz, high: 3.900 * MHz, default: 3.700 * MHz, mode: .lsb),
            BandPreset("ham40", "40m", low: 7.000 * MHz, high: 7.200 * MHz, default: 7.050 * MHz, mode: .lsb, channels: [
                ChannelPreset("FT8 7.074", 7.074 * MHz, mode: .usb, bandwidth: 3_000),
            ]),
            BandPreset("ham30", "30m", low: 10.100 * MHz, high: 10.150 * MHz, default: 10.120 * MHz, mode: .cw),
            BandPreset("ham20", "20m", low: 14.000 * MHz, high: 14.350 * MHz, default: 14.200 * MHz, mode: .usb, channels: [
                ChannelPreset("FT8 14.074", 14.074 * MHz, mode: .usb, bandwidth: 3_000),
            ]),
            BandPreset("ham17", "17m", low: 18.068 * MHz, high: 18.168 * MHz, default: 18.130 * MHz, mode: .usb),
            BandPreset("ham15", "15m", low: 21.000 * MHz, high: 21.450 * MHz, default: 21.300 * MHz, mode: .usb),
            BandPreset("ham12", "12m", low: 24.890 * MHz, high: 24.990 * MHz, default: 24.950 * MHz, mode: .usb),
            BandPreset("ham10", "10m", low: 28.000 * MHz, high: 29.700 * MHz, default: 28.500 * MHz, mode: .usb),
            BandPreset("ham6", "6m", low: 50 * MHz, high: 54 * MHz, default: 50.150 * MHz, mode: .usb),
            BandPreset("ham2", "2m", low: 144 * MHz, high: 148 * MHz, default: 144.640 * MHz,
                       mode: .nfm, bandwidth: 12.5 * kHz, step: 12.5 * kHz, channels: [
                           ChannelPreset("APRS 144.640", 144.640 * MHz),
                       ]),
            BandPreset("ham70", "70cm", low: 430 * MHz, high: 440 * MHz, default: 438.500 * MHz,
                       mode: .nfm, bandwidth: 12.5 * kHz, step: 12.5 * kHz),
        ]),
        BandGroup(id: "satellite", name: "卫星", symbol: "globe.asia.australia", category: .satellite, bands: [
            BandPreset("wxsat", "气象卫星 137 MHz", low: 137 * MHz, high: 138 * MHz, default: 137.9 * MHz,
                       mode: .wfm, bandwidth: 140 * kHz, step: 5 * kHz, channels: [
                           ChannelPreset("Meteor-M LRPT 137.900", 137.9 * MHz),
                           ChannelPreset("Meteor-M LRPT 137.100", 137.1 * MHz),
                       ]),
            BandPreset("iss", "国际空间站 ISS", low: 145.8 * MHz, high: 145.825 * MHz, default: 145.8 * MHz,
                       mode: .nfm, bandwidth: 15 * kHz, step: 5 * kHz, channels: [
                           ChannelPreset("ISS 语音 145.800", 145.800 * MHz),
                           ChannelPreset("ISS APRS 145.825", 145.825 * MHz),
                       ]),
            BandPreset("hamsat", "业余卫星 435–438", low: 435 * MHz, high: 438 * MHz, default: 436.5 * MHz,
                       mode: .nfm, bandwidth: 15 * kHz, step: 5 * kHz),
            BandPreset("inmarsat", "Inmarsat L 波段", low: 1525 * MHz, high: 1559 * MHz, default: 1541.45 * MHz,
                       mode: .usb, bandwidth: 3 * kHz, step: 1 * kHz),
            BandPreset("iridium", "铱星 Iridium", low: 1616 * MHz, high: 1626.5 * MHz, default: 1626.27 * MHz,
                       mode: .usb, bandwidth: 3 * kHz, step: 1 * kHz),
            BandPreset("geowx", "静止气象卫星 1.69 GHz", low: 1670 * MHz, high: 1710 * MHz, default: 1692.14 * MHz,
                       mode: .usb, bandwidth: 3 * kHz, step: 1 * kHz),
        ]),
        BandGroup(id: "public", name: "民用 / ISM", symbol: "dot.radiowaves.left.and.right", category: .publicUse, bands: [
            BandPreset("cb", "CB 27 MHz", low: 26.965 * MHz, high: 27.405 * MHz, default: 27.185 * MHz,
                       mode: .am, bandwidth: 8 * kHz, step: 10 * kHz),
            BandPreset("pmr", "公众对讲机 409 MHz", low: 409.75 * MHz, high: 409.9875 * MHz, default: 409.75 * MHz,
                       mode: .nfm, bandwidth: 12.5 * kHz, step: 12.5 * kHz),
            BandPreset("ism433", "ISM 433 MHz", low: 433.05 * MHz, high: 434.79 * MHz, default: 433.92 * MHz,
                       mode: .am, bandwidth: 20 * kHz, step: 25 * kHz),
            BandPreset("pmr446", "PMR446", low: 446.0 * MHz, high: 446.2 * MHz, default: 446.00625 * MHz,
                       mode: .nfm, bandwidth: 12.5 * kHz, step: 12.5 * kHz),
        ]),
    ]

    public static var allBands: [BandPreset] { groups.flatMap(\.bands) }

    public static func group(of band: BandPreset) -> BandGroup? {
        groups.first { $0.bands.contains(band) }
    }

    /// The narrowest band containing `frequency`.
    public static func band(containing frequency: Double) -> BandPreset? {
        allBands.filter { $0.contains(frequency) }.min { ($0.high - $0.low) < ($1.high - $1.low) }
    }
}
