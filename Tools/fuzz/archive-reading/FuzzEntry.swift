import Foundation

// 给 libFuzzer 的入口：和解包那几份源码编成同一个模块。每份输入读一遍，核「要么说一个词，要么守着上限」。
//   swiftc -O -sanitize=fuzzer,address -parse-as-library Sources/.../ArchiveReading/*.swift FuzzEntry.swift -o fuzzer
// 输入的头一个字节挑上限（默认的 / 很紧的）和入口（整个读 / 只解 deflate / 只解 gzip 的一段），其余是内容。

private let tight = ArchiveReader.Limits(archiveBytes: 20_000, entries: 6, entryBytes: 700, totalBytes: 2_000)

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzOneInput(_ start: UnsafeRawPointer?, _ count: Int) -> CInt {
    guard let start, count > 0 else { return 0 }
    let all = [UInt8](UnsafeRawBufferPointer(start: start, count: count))
    let mode = all[0]
    let bytes = Array(all[1...])
    switch mode % 4 {
    case 0, 1:
        let limits = mode % 4 == 0 ? ArchiveReader.Limits.standard : tight
        if let files = try? ArchiveReader.files(in: Data(bytes), limits: limits) {
            precondition(files.count <= limits.entries)
            precondition(files.reduce(0) { $0 + $1.count } <= limits.totalBytes)
            precondition(!files.contains { $0.count > limits.entryBytes })
        }
    case 2:
        var output: [UInt8] = []
        _ = try? Inflate.inflate(bytes, from: 0, to: bytes.count, into: &output, limit: 5000)
        precondition(output.count <= 5000)
    default:
        var output: [UInt8] = []
        _ = try? Gzip.member(bytes, at: 0, into: &output, limit: 5000)
        precondition(output.count <= 5000)
    }
    return 0
}
