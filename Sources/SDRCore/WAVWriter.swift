import Foundation

/// Streams 16-bit PCM WAV files. Thread-safe.
public final class WAVWriter: @unchecked Sendable {
    public let url: URL
    private let handle: FileHandle
    private let sampleRate: Int
    private let channels: Int
    private var dataBytes: UInt32 = 0
    private let lock = NSLock()
    private var closed = false

    public init(url: URL, sampleRate: Int, channels: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        handle.write(Self.header(sampleRate: sampleRate, channels: channels, dataBytes: 0))
    }

    /// Writes interleaved float samples in [-1, 1].
    public func write(interleaved samples: [Float]) {
        var pcm = Data(count: samples.count * 2)
        pcm.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                let v = max(-1, min(1, samples[i]))
                out[i] = Int16(v * 32_767).littleEndian
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        handle.write(pcm)
        dataBytes &+= UInt32(pcm.count)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? handle.seek(toOffset: 0)
        handle.write(Self.header(sampleRate: sampleRate, channels: channels, dataBytes: dataBytes))
        try? handle.close()
    }

    static func header(sampleRate: Int, channels: Int, dataBytes: UInt32) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let blockAlign = UInt16(channels * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * UInt32(blockAlign)); u16(blockAlign); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }
}
