import Foundation

/// Demodulation modes supported by the radio.
public enum DemodMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case wfm = "WFM"
    case nfm = "NFM"
    case am = "AM"
    case usb = "USB"
    case lsb = "LSB"
    case cw = "CW"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .wfm: return "宽带调频"
        case .nfm: return "窄带调频"
        case .am: return "调幅"
        case .usb: return "上边带"
        case .lsb: return "下边带"
        case .cw: return "等幅报"
        }
    }

    public var defaultBandwidth: Double {
        switch self {
        case .wfm: return 200_000
        case .nfm: return 12_500
        case .am: return 9_000
        case .usb, .lsb: return 2_700
        case .cw: return 500
        }
    }

    public var bandwidthRange: ClosedRange<Double> {
        switch self {
        case .wfm: return 50_000...220_000
        case .nfm: return 5_000...25_000
        case .am: return 3_000...20_000
        case .usb, .lsb: return 1_500...4_000
        case .cw: return 100...1_500
        }
    }

    public var defaultStep: Double {
        switch self {
        case .wfm: return 100_000
        case .nfm: return 12_500
        case .am: return 1_000
        case .usb, .lsb: return 100
        case .cw: return 50
        }
    }

    /// Audio passband relative to the tuned frequency, in Hz.
    public func passband(bandwidth: Double) -> (low: Double, high: Double) {
        switch self {
        case .usb: return (300, 300 + bandwidth)
        case .lsb: return (-(300 + bandwidth), -300)
        default: return (-bandwidth / 2, bandwidth / 2)
        }
    }
}
