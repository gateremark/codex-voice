import Foundation

public struct PCM16LEAssembler: Sendable {
    public enum AssemblyError: LocalizedError, Equatable, Sendable {
        case incompleteSample

        public var errorDescription: String? {
            switch self {
            case .incompleteSample:
                return "The PCM stream ended halfway through a 16-bit audio sample."
            }
        }
    }

    private var storage = Data()
    private var readOffset = 0

    public init() {}

    /// Coalesces arbitrary network chunks into playback buffers. The default
    /// is 80 ms at 24 kHz, which keeps scheduling overhead low while retaining
    /// responsive first audio.
    public mutating func append(
        _ data: Data,
        targetFrames: Int = 1_920
    ) -> [Data] {
        precondition(targetFrames > 0)
        guard !data.isEmpty else { return [] }

        storage.append(data)
        let targetBytes = targetFrames * MemoryLayout<Int16>.size
        var result: [Data] = []

        while storage.count - readOffset >= targetBytes {
            let end = readOffset + targetBytes
            result.append(storage.subdata(in: readOffset..<end))
            readOffset = end
        }
        compactIfUseful()
        return result
    }

    public mutating func finish() throws -> Data? {
        let remainingCount = storage.count - readOffset
        guard remainingCount.isMultiple(of: MemoryLayout<Int16>.size) else {
            reset()
            throw AssemblyError.incompleteSample
        }
        guard remainingCount > 0 else {
            reset()
            return nil
        }

        let result = storage.subdata(in: readOffset..<storage.count)
        reset()
        return result
    }

    public mutating func reset() {
        storage.removeAll(keepingCapacity: false)
        readOffset = 0
    }

    private mutating func compactIfUseful() {
        guard readOffset > 0,
              readOffset >= 65_536 || readOffset * 2 >= storage.count
        else { return }

        storage = Data(storage[readOffset...])
        readOffset = 0
    }
}
