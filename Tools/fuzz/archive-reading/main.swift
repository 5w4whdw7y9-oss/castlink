import Foundation

// 对照测试用的小程序：和解包那几份源码编成同一个模块（所以够得着里面不公开的函数）。
// 标准输入：一份份输入，每份前面 4 个字节小端长度。标准输出：每份一行结果。
// 用法：probe inflate | gzip | files

let mode = CommandLine.arguments.dropFirst().first ?? "files"
let everything = [UInt8](FileHandle.standardInput.readDataToEndOfFile())
var offset = 0
var lines: [String] = []
let roomy = 1 << 26

while let length = everything.le32(at: offset), offset + 4 + length <= everything.count {
    let item = Array(everything[(offset + 4)..<(offset + 4 + length)])
    offset += 4 + length
    switch mode {
    case "inflate":
        var output: [UInt8] = []
        do {
            let next = try Inflate.inflate(item, from: 0, to: item.count, into: &output, limit: roomy)
            lines.append("ok \(next) \(output.count) \(CRC32.checksum(output[...]))")
        } catch {
            lines.append("fail \(error)")
        }
    case "gzip":
        var output: [UInt8] = []
        do {
            let next = try Gzip.member(item, at: 0, into: &output, limit: roomy)
            lines.append("ok \(next) \(output.count) \(CRC32.checksum(output[...]))")
        } catch {
            lines.append("fail \(error)")
        }
    default:
        do {
            let files = try ArchiveReader.files(in: Data(item))
            let each = files.map { "\($0.count):\(CRC32.checksum([UInt8]($0)[...]))" }
            lines.append("ok \(files.count) " + each.joined(separator: ","))
        } catch {
            lines.append("fail \(error)")
        }
    }
}
FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
