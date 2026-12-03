import Foundation

/// Parsing and formatting helpers for frequencies.
public enum FrequencyFormat {
    /// Parses "98.2M", "7074k", "1.09G", "145.8" (bare numbers ≤ 1766 are MHz, ≤ 1 766 000 are kHz).
    public static func parse(_ text: String) -> Double? {
        var s = text.trimmingCharacters(in: .whitespaces).lowercased()
        s = s.replacingOccurrences(of: "hz", with: "").replacingOccurrences(of: ",", with: "")
        s = s.replacingOccurrences(of: " ", with: "")
        guard !s.isEmpty else { return nil }
        var multiplier: Double?
        if let last = s.last, "kmg".contains(last) {
            multiplier = last == "k" ? 1e3 : last == "m" ? 1e6 : 1e9
            s.removeLast()
        }
        guard let value = Double(s), value > 0 else { return nil }
        if let multiplier { return value * multiplier }
        if value <= 1_766 { return value * 1e6 }
        if value <= 1_766_000 { return value * 1e3 }
        return value
    }

    /// "98.200 MHz", "7.074 MHz", "639 kHz".
    public static func short(_ hz: Double) -> String {
        if hz >= 1e6 {
            let mhz = hz / 1e6
            let decimals = (hz.truncatingRemainder(dividingBy: 1_000) == 0) ? 3 : 6
            return String(format: "%.\(decimals)f MHz", mhz)
        }
        return String(format: "%.1f kHz", hz / 1e3)
    }

    /// Compact bandwidth string: "200 kHz", "12.5 kHz", "500 Hz".
    public static func bandwidth(_ hz: Double) -> String {
        if hz >= 1_000 {
            let k = hz / 1_000
            return k == k.rounded() ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k)
        }
        return String(format: "%.0f Hz", hz)
    }
}
