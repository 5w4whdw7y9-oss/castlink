import Foundation

/// 只读地打开一个压缩包（zip、tar、tar.gz），拿出里面每个普通文件的内容。
///
/// 给「导入配件证书」用。选进来的包是外面来的，里面写什么都有可能，所以：
/// - **只在内存里读**，什么都不往磁盘上解。条目的名字只在这里面用来跳过明显无关的，不拿来拼路径，
///   也不交给调用的人——出不了这个模块，也就进不了记录。
/// - **每一处长度和偏移都核过边界**。坏输入只会得到一个 `Failure`，不会越界，不会卡住。
/// - **有上限**（`Limits`）。哪一条超了整包不要；解压是边解边数，到线当场停，不会先解出一大块再扔。
/// - 解压（deflate）是这里自己写的只解不压的一份，不用系统的、也不链 zlib：Linux 上被乱输入测过的
///   和上手机的是同一份代码。
///
/// 认的三种：`.zip`（不压缩的和 deflate 压缩的）、`.tar`（v7、ustar、pax、GNU 的长名字）、
/// `.tar.gz` / `.tgz`。不认的会说是哪一种不认（带口令、ZIP64、分卷、别的压缩办法）。
public enum ArchiveReader {
    public struct Limits: Equatable, Sendable {
        /// 选进来的那个文件本身最多多大。
        public var archiveBytes: Int
        /// 包里最多几个条目（目录、链接这些不读的也算）。
        public var entries: Int
        /// 单个文件解出来最多多大。包里**自报**超过这个数的条目不解、直接跳过；
        /// 自报不超、解出来却超过自报大小的，是包在说谎，整包不要。
        public var entryBytes: Int
        /// 解出来的总量最多多大。`.tar.gz` 外面那一层解出来的也按这个数算。
        public var totalBytes: Int

        public init(
            archiveBytes: Int = 256 * 1024, entries: Int = 64, entryBytes: Int = 64 * 1024,
            totalBytes: Int = 256 * 1024
        ) {
            self.archiveBytes = archiveBytes
            self.entries = entries
            self.entryBytes = entryBytes
            self.totalBytes = totalBytes
        }

        /// 导入配件证书用的那一组数。
        public static let standard = Limits()
    }

    /// 读不了时是哪一种读不了。只有这几个词：不带条目的名字，不带任何内容。
    public enum Failure: Error, Equatable, Sendable, CaseIterable {
        /// 不是这里认得的任何一种包。
        case notAnArchive
        /// 包本身，或者解出来的东西，超过了上限。
        case tooLarge
        /// 条目太多。
        case tooManyEntries
        /// 带口令的。
        case encrypted
        /// ZIP64（给很大的包用的扩展写法）。
        case zip64
        /// 分卷的。
        case multiDisk
        /// 看得出是压缩过的东西，可是压缩的办法这里不解：zip 里 deflate 以外的办法；bzip2、xz、7z、rar、
        /// zstd；或者 gzip 里面不是 tar。
        case unsupportedCompression
        /// 是这里认得的一种包，可是内容对不上：截断了、校验不过、长度或偏移说谎。
        case damaged
    }

    /// 包里每个普通文件的内容，按包里的先后。
    ///
    /// 不给的：目录、符号链接、硬链接、设备这些不是普通文件的；`__MACOSX/` 下面的、名字以 `._` 开头的、
    /// `.DS_Store`；自报超过 `limits.entryBytes` 的。包里套着的包当普通文件给出来，不往里解。
    ///
    /// 用完之后这里不留内容的拷贝：自己手里的中间缓冲在返回前抹成 0（尽力而为）。交出去的那几份和
    /// 传进来的那一份归调用的人管。
    public static func files(in archive: Data, limits: Limits = .standard) throws(Failure) -> [Data] {
        guard archive.count <= limits.archiveBytes else { throw .tooLarge }
        var bytes = [UInt8](archive)
        defer { wipe(&bytes) }

        var files: [Data] = []
        do throws(Failure) {
            switch Container(bytes) {
            case .zip:
                try Zip.read(bytes, limits: limits, into: &files)
            case .gzip:
                var unpacked: [UInt8] = []
                unpacked.reserveCapacity(max(0, limits.totalBytes))
                defer { wipe(&unpacked) }
                try Gzip.unpack(bytes, into: &unpacked, limit: limits.totalBytes)
                guard Tar.looksLikeTar(unpacked) else { throw Failure.unsupportedCompression }
                try Tar.read(unpacked, limits: limits, into: &files)
            case .tar:
                try Tar.read(bytes, limits: limits, into: &files)
            case .somethingElseCompressed:
                throw Failure.unsupportedCompression
            case .unknown:
                throw Failure.notAnArchive
            }
        } catch {
            for index in files.indices { wipe(&files[index]) }
            throw error
        }
        return files
    }
}

/// 看开头（zip 还看末尾）认出是哪一种包。
enum Container: Equatable {
    case zip, gzip, tar, somethingElseCompressed, unknown

    init(_ bytes: [UInt8]) {
        if Zip.looksLikeZip(bytes) {
            self = .zip
        } else if Gzip.looksLikeGzip(bytes) {
            self = .gzip
        } else if Tar.looksLikeTar(bytes) {
            self = .tar
        } else if Self.otherFormats.contains(where: { bytes.starts(with: $0) }) {
            self = .somethingElseCompressed
        } else {
            self = .unknown
        }
    }

    /// 别的常见压缩包的开头几个字节：认出来只为了能说一句「不支持此压缩格式」，不解。
    private static let otherFormats: [[UInt8]] = [
        [0x42, 0x5A, 0x68],  // bzip2
        [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00],  // xz
        [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C],  // 7z
        [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07],  // rar
        [0x28, 0xB5, 0x2F, 0xFD],  // zstd
        [0x1F, 0x9D],  // compress（.Z）
        [0x4C, 0x5A, 0x49, 0x50],  // lzip
    ]
}

/// 条目的名字只拿来做这一件事：看它是不是明显无关的那几样。
enum EntryName {
    /// `__MACOSX/` 下面的、名字以 `._` 开头的（苹果系统打包时给每个文件附带的那一份）、`.DS_Store`。
    static func isClutter(_ name: ArraySlice<UInt8>) -> Bool {
        let parts = name.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
        if parts.contains(where: { $0.elementsEqual("__MACOSX".utf8) }) { return true }
        guard let last = parts.last else { return false }
        return last.starts(with: "._".utf8) || last.elementsEqual(".DS_Store".utf8)
    }

    /// 以 `/` 结尾的是目录（zip 和老写法的 tar 都这样记目录）。
    static func isDirectory(_ name: ArraySlice<UInt8>) -> Bool {
        name.last == UInt8(ascii: "/")
    }
}

/// 把自己手里这份字节抹成 0 再放手。尽力而为：只管得到这一份。
///
/// 清零走的是编译器不许省掉的那一种（`zero`）：这个模块连 Debug 都开着优化，「马上要放掉的内存先清零」写成
/// 普通的循环，会被当成没用的写入整段删掉。
func wipe(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { zero($0) }
}

/// 同上，清一份 `Data`（出错那条路上已经拿出来的那几份）。这一份和别人共着存储的话，清到的是新拷出来的
/// 那一块——这里的每一份都是自己单独的一块，不共。
func wipe(_ data: inout Data) {
    data.withUnsafeMutableBytes { zero($0) }
}

private func zero(_ raw: UnsafeMutableRawBufferPointer) {
    guard let base = raw.baseAddress, raw.count > 0 else { return }
    #if canImport(Darwin)
    _ = memset_s(base, raw.count, 0, raw.count)
    #else
    explicit_bzero(base, raw.count)
    #endif
}

extension Array where Element == UInt8 {
    /// 小端 16 位。读不到（越出这段字节）是 nil。
    func le16(at offset: Int) -> Int? {
        guard offset >= 0, offset <= count - 2 else { return nil }
        return Int(self[offset]) | Int(self[offset + 1]) << 8
    }

    /// 小端 32 位。读不到是 nil。
    func le32(at offset: Int) -> Int? {
        guard offset >= 0, offset <= count - 4 else { return nil }
        return Int(self[offset]) | Int(self[offset + 1]) << 8 | Int(self[offset + 2]) << 16
            | Int(self[offset + 3]) << 24
    }

    /// 同上，读不到就是包坏了。
    func u16(_ offset: Int) throws(ArchiveReader.Failure) -> Int {
        guard let value = le16(at: offset) else { throw .damaged }
        return value
    }

    func u32(_ offset: Int) throws(ArchiveReader.Failure) -> Int {
        guard let value = le32(at: offset) else { throw .damaged }
        return value
    }
}
