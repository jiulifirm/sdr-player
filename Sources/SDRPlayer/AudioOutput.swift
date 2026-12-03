import AVFoundation
import Foundation

/// Plays 48 kHz interleaved stereo float audio pushed from the DSP thread.
final class AudioOutput: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let ring = AudioRing(capacityFrames: 48_000 * 2)
    private let paramLock = NSLock()
    private var _volume: Float = 0.6
    private var _muted = false
    private var _scannerSilent = false

    var volume: Float {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _volume }
        set { paramLock.lock(); _volume = newValue; paramLock.unlock() }
    }

    var muted: Bool {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _muted }
        set { paramLock.lock(); _muted = newValue; paramLock.unlock() }
    }

    var scannerSilent: Bool {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _scannerSilent }
        set {
            paramLock.lock()
            _scannerSilent = newValue
            paramLock.unlock()
            if newValue { ring.clear() }
        }
    }

    func start() throws {
        ring.clear()
        if sourceNode == nil {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
            let ring = ring
            let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList -> OSStatus in
                let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
                let frames = Int(frameCount)
                guard buffers.count >= 2,
                      let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                      let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let got = ring.read(left: left, right: right, frames: frames)
                if got < frames {
                    for i in got..<frames { left[i] = 0; right[i] = 0 }
                }
                let silent = (self?.muted ?? true) || (self?.scannerSilent ?? false)
                let gain: Float = silent ? 0 : (self?.volume ?? 0)
                for i in 0..<got {
                    left[i] *= gain
                    right[i] *= gain
                }
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            sourceNode = node
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func stop() {
        engine.pause()
        ring.clear()
    }

    func write(_ interleaved: [Float]) {
        ring.write(interleaved)
    }
}

/// Lock-protected stereo ring buffer with simple drift control: the SDR clock and the sound card
/// clock differ slightly, so excess latency is trimmed and playback waits for a small prefill.
final class AudioRing: @unchecked Sendable {
    private var storage: [Float]
    private let capacity: Int
    private var readIndex = 0
    private var fill = 0
    private var primed = false
    private let lock = NSLock()
    private let prefill = 4_800        // 100 ms
    private let maxLatency = 19_200    // 400 ms
    private let trimTo = 7_200         // 150 ms

    init(capacityFrames: Int) {
        capacity = capacityFrames
        storage = [Float](repeating: 0, count: capacityFrames * 2)
    }

    func clear() {
        lock.lock()
        readIndex = 0
        fill = 0
        primed = false
        lock.unlock()
    }

    func write(_ interleaved: [Float]) {
        let frames = interleaved.count / 2
        guard frames > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if fill + frames > maxLatency {
            let drop = fill + frames - trimTo
            let dropFromBuffer = min(drop, fill)
            readIndex = (readIndex + dropFromBuffer) % capacity
            fill -= dropFromBuffer
        }
        let toWrite = min(frames, capacity - fill)
        var writeIndex = (readIndex + fill) % capacity
        let start = frames - toWrite
        interleaved.withUnsafeBufferPointer { src in
            for i in start..<frames {
                storage[2 * writeIndex] = src[2 * i]
                storage[2 * writeIndex + 1] = src[2 * i + 1]
                writeIndex += 1
                if writeIndex == capacity { writeIndex = 0 }
            }
        }
        fill += toWrite
        if fill >= prefill { primed = true }
    }

    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard primed else { return 0 }
        let n = min(frames, fill)
        var r = readIndex
        for i in 0..<n {
            left[i] = storage[2 * r]
            right[i] = storage[2 * r + 1]
            r += 1
            if r == capacity { r = 0 }
        }
        readIndex = r
        fill -= n
        if n < frames { primed = false }
        return n
    }
}
