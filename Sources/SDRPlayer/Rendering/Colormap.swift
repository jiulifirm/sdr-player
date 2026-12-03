import Foundation

/// 256-entry RGBA colour maps for the waterfall and spectrum fill.
enum Colormap {
    static func rgba(_ palette: Palette) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: 256 * 4)
        for i in 0..<256 {
            let t = Double(i) / 255
            let (r, g, b) = color(palette, t)
            out[i * 4] = UInt8(max(0, min(255, r * 255)))
            out[i * 4 + 1] = UInt8(max(0, min(255, g * 255)))
            out[i * 4 + 2] = UInt8(max(0, min(255, b * 255)))
            out[i * 4 + 3] = 255
        }
        return out
    }

    static func color(_ palette: Palette, _ t: Double) -> (Double, Double, Double) {
        switch palette {
        case .classic:
            return gradient(t, stops: [
                (0.00, (0.00, 0.00, 0.05)),
                (0.20, (0.00, 0.05, 0.45)),
                (0.40, (0.00, 0.55, 0.90)),
                (0.60, (0.95, 0.95, 0.10)),
                (0.80, (1.00, 0.25, 0.00)),
                (1.00, (1.00, 1.00, 1.00)),
            ])
        case .turbo:
            // Google "Turbo" polynomial approximation.
            let r = 0.13572138 + t * (4.61539260 + t * (-42.66032258 + t * (132.13108234 + t * (-152.94239396 + t * 59.28637943))))
            let g = 0.09140261 + t * (2.19418839 + t * (4.84296658 + t * (-14.18503333 + t * (4.27729857 + t * 2.82956604))))
            let b = 0.10667330 + t * (12.64194608 + t * (-60.58204836 + t * (110.36276771 + t * (-89.90310912 + t * 27.34824973))))
            return (r, g, b)
        case .green:
            return gradient(t, stops: [
                (0.0, (0.00, 0.02, 0.00)),
                (0.5, (0.05, 0.55, 0.10)),
                (0.8, (0.45, 0.95, 0.35)),
                (1.0, (0.95, 1.00, 0.85)),
            ])
        case .gray:
            return (t, t, t)
        }
    }

    private static func gradient(_ t: Double, stops: [(Double, (Double, Double, Double))]) -> (Double, Double, Double) {
        guard let first = stops.first else { return (0, 0, 0) }
        if t <= first.0 { return first.1 }
        for i in 1..<stops.count {
            let (p1, c1) = stops[i]
            let (p0, c0) = stops[i - 1]
            if t <= p1 {
                let f = (t - p0) / (p1 - p0)
                return (c0.0 + (c1.0 - c0.0) * f, c0.1 + (c1.1 - c0.1) * f, c0.2 + (c1.2 - c0.2) * f)
            }
        }
        return stops.last!.1
    }
}
