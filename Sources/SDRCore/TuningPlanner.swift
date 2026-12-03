import Foundation

/// Chooses the hardware centre frequency for a tuned frequency.
public enum TuningPlanner {
    /// The V4's 28.8 MHz upconverter LO leaks in at RF 0 Hz with near full-scale power.
    /// Keep 0 Hz this far outside the sampled band so it cannot overload the ADC.
    public static let zeroHzGuard: Double = 400_000

    /// Lowest allowed centre frequency for a sample rate.
    public static func minimumCenter(sampleRate: Double) -> Double {
        sampleRate / 2 + zeroHzGuard
    }

    /// Largest usable |tuned − centre| for a mode/bandwidth.
    public static func usableOffset(sampleRate: Double, mode: DemodMode, bandwidth: Double) -> Double {
        sampleRate / 2 - reach(mode: mode, bandwidth: bandwidth) - sampleRate * 0.03
    }

    static func reach(mode: DemodMode, bandwidth: Double) -> Double {
        let pb = mode.passband(bandwidth: bandwidth)
        return max(abs(pb.low), abs(pb.high))
    }

    /// Whether the current centre can stay as is.
    public static func centerIsValid(_ center: Double, tuned: Double, sampleRate: Double, mode: DemodMode, bandwidth: Double) -> Bool {
        let offset = abs(tuned - center)
        let reach = reach(mode: mode, bandwidth: bandwidth)
        return offset <= usableOffset(sampleRate: sampleRate, mode: mode, bandwidth: bandwidth)
            && offset >= reach + 5_000                        // clear of the DC spike
            && center >= minimumCenter(sampleRate: sampleRate) // clear of the 0 Hz LO leak
    }

    /// A new centre that keeps the station clear of the DC spike (station sits left of centre).
    public static func center(for tuned: Double, sampleRate: Double, mode: DemodMode, bandwidth: Double) -> Double {
        let reach = reach(mode: mode, bandwidth: bandwidth)
        var center = tuned + max(sampleRate / 8, reach + 20_000)
        center = max(center, minimumCenter(sampleRate: sampleRate))
        return min(center, RtlSdrDevice.maxFrequency)
    }
}
