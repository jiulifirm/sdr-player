import Foundation
import CRtlSdr

/// USB identity of an attached RTL-SDR dongle.
public struct SDRDeviceInfo: Identifiable, Hashable, Sendable {
    public let index: Int
    public let name: String
    public let manufacturer: String
    public let product: String
    public let serial: String

    public var id: String { "\(index)-\(serial)" }

    public var displayName: String {
        let vendor = manufacturer.isEmpty ? name : "\(manufacturer) \(product)"
        return serial.isEmpty ? vendor : "\(vendor) · SN \(serial)"
    }
}

public enum SDRError: LocalizedError {
    case noDevice
    case openFailed(Int32)
    case notOpen
    case configFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noDevice: return "未检测到 RTL-SDR 设备，请确认已插入 USB。"
        case .openFailed(let code): return "无法打开 RTL-SDR 设备（错误码 \(code)），可能正被其他程序占用（如 Gqrx / rtl_test）。"
        case .notOpen: return "设备尚未打开。"
        case .configFailed(let what): return "设备配置失败：\(what)"
        }
    }
}

/// Thin Swift wrapper over librtlsdr.
///
/// Frequency/gain setters may be called from any thread while streaming (librtlsdr serialises
/// USB control transfers internally); start/stop must be called from one controlling thread.
public final class RtlSdrDevice: @unchecked Sendable {
    /// RTL-SDR Blog V4: 0.5–28.8 MHz through the built-in upconverter, 28.8–1766 MHz through the R828D.
    public static let minFrequency: Double = 500_000
    public static let maxFrequency: Double = 1_766_000_000

    public static func enumerate() -> [SDRDeviceInfo] {
        let count = Int(rtlsdr_get_device_count())
        return (0..<count).map { index in
            var manufacturer = [CChar](repeating: 0, count: 256)
            var product = [CChar](repeating: 0, count: 256)
            var serial = [CChar](repeating: 0, count: 256)
            _ = rtlsdr_get_device_usb_strings(UInt32(index), &manufacturer, &product, &serial)
            let name = rtlsdr_get_device_name(UInt32(index)).map { String(cString: $0) } ?? "RTL-SDR"
            return SDRDeviceInfo(
                index: index,
                name: name,
                manufacturer: String(cString: manufacturer),
                product: String(cString: product),
                serial: String(cString: serial)
            )
        }
    }

    public let info: SDRDeviceInfo
    /// Supported manual tuner gains in tenths of a dB (e.g. 496 = 49.6 dB).
    public private(set) var tunerGains: [Int] = []
    public private(set) var tunerName: String = "Unknown"
    public private(set) var lastStreamResult: Int32 = 0

    private var dev: OpaquePointer?
    private var handler: ((UnsafePointer<UInt8>, Int) -> Void)?
    private let streamDone = DispatchSemaphore(value: 0)
    private var streaming = false
    private var currentPPM: Int = 0

    public init(index: Int) throws {
        let all = RtlSdrDevice.enumerate()
        guard index < all.count else { throw SDRError.noDevice }
        info = all[index]

        var handle: OpaquePointer?
        let result = rtlsdr_open(&handle, UInt32(index))
        guard result == 0, let handle else { throw SDRError.openFailed(result) }
        dev = handle

        let count = rtlsdr_get_tuner_gains(handle, nil)
        if count > 0 {
            var gains = [Int32](repeating: 0, count: Int(count))
            _ = rtlsdr_get_tuner_gains(handle, &gains)
            tunerGains = gains.map(Int.init)
        }
        tunerName = Self.describe(tuner: rtlsdr_get_tuner_type(handle))
    }

    deinit { close() }

    public func close() {
        stopStreaming()
        if let dev { rtlsdr_close(dev) }
        dev = nil
    }

    // MARK: - Configuration

    @discardableResult
    public func setCenterFrequency(_ hz: Double) -> Bool {
        guard let dev else { return false }
        let clamped = min(max(hz, 0), Self.maxFrequency)
        return rtlsdr_set_center_freq(dev, UInt32(clamped.rounded())) == 0
    }

    @discardableResult
    public func setSampleRate(_ rate: Double) -> Bool {
        guard let dev else { return false }
        return rtlsdr_set_sample_rate(dev, UInt32(rate.rounded())) == 0
    }

    /// `true` = tuner AGC, `false` = manual gain.
    public func setAutoGain(_ on: Bool) {
        guard let dev else { return }
        _ = rtlsdr_set_tuner_gain_mode(dev, on ? 0 : 1)
    }

    public func setGain(tenthsDb: Int) {
        guard let dev else { return }
        _ = rtlsdr_set_tuner_gain(dev, Int32(tenthsDb))
    }

    public func setPPM(_ ppm: Int) {
        guard let dev, ppm != currentPPM else { return }
        if rtlsdr_set_freq_correction(dev, Int32(ppm)) == 0 { currentPPM = ppm }
    }

    public func setBiasTee(_ on: Bool) {
        guard let dev else { return }
        _ = rtlsdr_set_bias_tee(dev, on ? 1 : 0)
    }

    // MARK: - Streaming

    /// Starts asynchronous reading on a dedicated thread. `handler` receives interleaved unsigned 8-bit I/Q.
    public func startStreaming(
        bufferCount: Int = 12,
        bufferLength: Int = 65_536,
        handler: @escaping (UnsafePointer<UInt8>, Int) -> Void
    ) throws {
        guard let dev else { throw SDRError.notOpen }
        guard !streaming else { return }
        self.handler = handler
        _ = rtlsdr_reset_buffer(dev)
        streaming = true

        let context = Unmanaged.passUnretained(self).toOpaque()
        let thread = Thread { [self] in
            self.lastStreamResult = rtlsdr_read_async(
                dev, rtlSdrReadCallback, context, UInt32(bufferCount), UInt32(bufferLength)
            )
            self.streamDone.signal()
        }
        thread.name = "rtlsdr.read"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func stopStreaming() {
        guard streaming, let dev else { return }
        _ = rtlsdr_cancel_async(dev)
        _ = streamDone.wait(timeout: .now() + 3)
        streaming = false
        handler = nil
    }

    fileprivate func deliver(_ buffer: UnsafePointer<UInt8>, _ length: Int) {
        handler?(buffer, length)
    }

    private static func describe(tuner: rtlsdr_tuner) -> String {
        switch tuner {
        case RTLSDR_TUNER_E4000: return "Elonics E4000"
        case RTLSDR_TUNER_FC0012: return "Fitipower FC0012"
        case RTLSDR_TUNER_FC0013: return "Fitipower FC0013"
        case RTLSDR_TUNER_FC2580: return "FCI FC2580"
        case RTLSDR_TUNER_R820T: return "Rafael Micro R820T"
        case RTLSDR_TUNER_R828D: return "Rafael Micro R828D"
        default: return "Unknown"
        }
    }
}

private func rtlSdrReadCallback(_ buffer: UnsafeMutablePointer<UInt8>?, _ length: UInt32, _ context: UnsafeMutableRawPointer?) {
    guard let buffer, let context else { return }
    let device = Unmanaged<RtlSdrDevice>.fromOpaque(context).takeUnretainedValue()
    device.deliver(UnsafePointer(buffer), Int(length))
}
