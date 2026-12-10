import Foundation

/// 边收边写的 WAV 文件（单声道、16 位小端 PCM）。每写一块就把头里的两个长度改对：进程被信号带走时
/// 文件也是完整的，拿去就能听。
final class WAVFile: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var dataBytes: UInt32 = 0

    init(path: String, sampleRate: Int) throws {
        guard FileManager.default.createFile(atPath: path, contents: nil),
            let handle = FileHandle(forWritingAtPath: path)
        else { throw ToolError("写不了 \(path)") }
        self.handle = handle
        handle.write(Self.header(sampleRate: sampleRate, dataBytes: 0))
    }

    /// 追加一块声音。
    func append(_ pcm: Data) {
        lock.withLock {
            handle.seekToEndOfFile()
            handle.write(pcm)
            dataBytes &+= UInt32(truncatingIfNeeded: pcm.count)
            handle.seek(toFileOffset: 4)
            handle.write(Self.little(36 &+ dataBytes))
            handle.seek(toFileOffset: 40)
            handle.write(Self.little(dataBytes))
        }
    }

    /// 44 字节的头：RIFF / WAVE / fmt（PCM、单声道、16 位）/ data。
    static func header(sampleRate: Int, dataBytes: UInt32) -> Data {
        let rate = UInt32(sampleRate)
        var header = Data("RIFF".utf8) + little(36 &+ dataBytes) + Data("WAVEfmt ".utf8)
        header += little(16) + Data([1, 0, 1, 0]) + little(rate) + little(rate &* 2) + Data([2, 0, 16, 0])
        header += Data("data".utf8) + little(dataBytes)
        return header
    }

    private static func little(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
