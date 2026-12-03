import Foundation

public struct DeviceSettings: Equatable, Sendable {
    public var sampleRate: Double = 2_400_000
    public var centerFrequency: Double = 97_900_000
    public var autoGain: Bool = false
    public var gainTenthsDb: Int = 364
    public var ppm: Int = 0
    public var biasTee: Bool = false

    public init() {}
}

/// Owns the device, the DSP thread and the pipeline.
///
/// Threading: USB read thread → (copy) → serial DSP queue → `audioHandler`.
/// Public methods are intended to be called from a single controlling thread (the main thread).
public final class RadioEngine: @unchecked Sendable {
    public let spectrumStore = SpectrumStore()
    public private(set) var tunerGains: [Int] = []
    public private(set) var tunerName = ""
    public private(set) var deviceInfo: SDRDeviceInfo?
    public private(set) var isRunning = false

    /// Interleaved stereo float audio at 48 kHz, delivered on the DSP thread.
    public var audioHandler: (([Float]) -> Void)? {
        didSet { pipeline?.audioHandler = audioHandler }
    }

    private var device: RtlSdrDevice?
    private var pipeline: RadioPipeline?
    private let dspQueue = DispatchQueue(label: "sdr-player.dsp", qos: .userInteractive)
    private let counterLock = NSLock()
    private var queuedBlocks = 0
    private var droppedBlocks = 0
    private var iqHandle: FileHandle?
    private var iqBytes: UInt64 = 0

    public init() {}

    public func start(deviceIndex: Int, settings: DeviceSettings, config: RadioConfig) throws {
        stop()
        let device = try RtlSdrDevice(index: deviceIndex)
        guard device.setSampleRate(settings.sampleRate) else {
            device.close()
            throw SDRError.configFailed("采样率 \(settings.sampleRate)")
        }
        device.setCenterFrequency(settings.centerFrequency)
        device.setPPM(settings.ppm)
        device.setAutoGain(settings.autoGain)
        if !settings.autoGain { device.setGain(tenthsDb: settings.gainTenthsDb) }
        device.setBiasTee(settings.biasTee)

        var config = config
        config.centerFrequency = settings.centerFrequency
        let pipeline = RadioPipeline(sampleRate: settings.sampleRate, config: config, spectrumStore: spectrumStore)
        pipeline.audioHandler = audioHandler

        self.device = device
        self.pipeline = pipeline
        tunerGains = device.tunerGains
        tunerName = device.tunerName
        deviceInfo = device.info
        counterLock.lock()
        queuedBlocks = 0
        droppedBlocks = 0
        counterLock.unlock()
        spectrumStore.reset()

        try device.startStreaming { [weak self] buffer, length in
            self?.enqueue(buffer, length)
        }
        isRunning = true
    }

    public func stop() {
        guard let device else { return }
        device.stopStreaming()
        dspQueue.sync {}
        stopIQRecording()
        device.setBiasTee(false)
        device.close()
        self.device = nil
        pipeline = nil
        isRunning = false
    }

    // MARK: - Live control

    public func setCenterFrequency(_ hz: Double) {
        device?.setCenterFrequency(hz)
    }

    public func setAutoGain(_ on: Bool, manualGain: Int) {
        device?.setAutoGain(on)
        if !on { device?.setGain(tenthsDb: manualGain) }
    }

    public func setGain(tenthsDb: Int) { device?.setGain(tenthsDb: tenthsDb) }
    public func setPPM(_ ppm: Int) { device?.setPPM(ppm) }
    public func setBiasTee(_ on: Bool) { device?.setBiasTee(on) }

    public func updateConfig(_ change: (inout RadioConfig) -> Void) {
        pipeline?.update(change)
    }

    public var stats: RadioStats { pipeline?.stats ?? RadioStats() }

    public var droppedBlockCount: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return droppedBlocks
    }

    // MARK: - Raw I/Q recording (unsigned 8-bit interleaved, ".cu8")

    public func startIQRecording(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        counterLock.lock()
        iqHandle = handle
        iqBytes = 0
        counterLock.unlock()
    }

    public func stopIQRecording() {
        counterLock.lock()
        let handle = iqHandle
        iqHandle = nil
        counterLock.unlock()
        try? handle?.close()
    }

    public var iqRecordedBytes: UInt64 {
        counterLock.lock()
        defer { counterLock.unlock() }
        return iqBytes
    }

    // MARK: - Internals

    private func enqueue(_ buffer: UnsafePointer<UInt8>, _ length: Int) {
        let data = Data(bytes: buffer, count: length)
        counterLock.lock()
        let iq = iqHandle
        if iq != nil { iqBytes += UInt64(length) }
        if queuedBlocks > 16 {
            droppedBlocks += 1
            counterLock.unlock()
            iq?.write(data)
            return
        }
        queuedBlocks += 1
        counterLock.unlock()
        iq?.write(data)

        guard let pipeline else { return }
        dspQueue.async { [weak self] in
            data.withUnsafeBytes { raw in
                pipeline.process(bytes: raw.bindMemory(to: UInt8.self).baseAddress!, count: length)
            }
            guard let self else { return }
            self.counterLock.lock()
            self.queuedBlocks -= 1
            self.counterLock.unlock()
        }
    }
}
