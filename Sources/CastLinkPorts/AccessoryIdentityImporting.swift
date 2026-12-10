import Foundation

/// 用户导入的配件证书要凑齐的两样。叶证书不用另给：它在证书链里。
public enum AccessoryIdentityPart: String, Sendable, Equatable, CaseIterable {
    case certificateChain
    case privateKey
}

/// 导入、移除没成时是哪里不对。只有类别：界面照它挑一句话，不带文件名、不带证书里的任何内容、不带系统给的说明。
///
/// 实现那一头（按内容认文件、解包、校验、存钥匙串）各有更细的词，接到这里时并成界面分得开的这几种——
/// 界面上说法一样的不拆成两种。
public enum AccessoryIdentityImportProblem: String, Sendable, Equatable, CaseIterable {
    /// 这一次选的文件里一个认得出的都没有。
    case nothingRecognized
    /// 这一次一样都没收下、选的文件里有读不出的（多半是云盘上还没下载到本机的）：不是认不出，别说成「没找到」。
    case filesUnreadable
    /// 一次选得太多（实现那一头有个数上限，超了一个都不读）：再试同样的选法还是不行，要说怎么选。
    case tooManyFiles
    /// 私钥是别种写法（PEM、PKCS#8、`.p12`），这一版不认。
    case unsupportedPrivateKey
    /// 证书链认出来了，读不出。
    case certificateUnreadable
    /// 私钥认出来了，建不成一把能用的钥匙。
    case privateKeyUnreadable
    /// 证书链里没有哪一张和私钥对得上（另给的叶证书不在证书链里也算这一种）。
    case mismatch
    /// 一次直接选进来的几个文件里有两套。不替用户挑，请他重新选。
    case multipleIdentities
    /// 同一个压缩包里就有两套：要用户去改包。
    case multipleIdentitiesInArchive
    case archiveTooLarge
    case archiveUnreadable
    case archiveEncrypted
    case archiveUnsupported
    /// 都验过了，往钥匙串里存的那一下没成。
    case notStored
    /// 存着的那一套这一刻读不出（重启之后还没解锁过手机之类）：不是没有，不要让用户重新导入。
    case temporarilyUnreadable
    /// 移除没成（`remove()` 回 false 时界面自己用，`add` 不回它）。
    case notRemoved
    /// 别的。
    case other
}

/// 收进用户选的一批文件之后的情形。
public struct AccessoryIdentityImportOutcome: Sendable, Equatable {
    /// 到这一次为止已经选好的（这一次没收下新的，先前选的照样在）。
    public var chosen: [AccessoryIdentityPart]
    /// 这一次哪里不对；有的话这一次没存。两样没凑齐不算不对，看 `lacking`。
    public var problem: AccessoryIdentityImportProblem?
    /// 两样凑齐、验过、存好了。之后 `chosen` 清空。
    public var stored: Bool

    public init(
        chosen: [AccessoryIdentityPart] = [], problem: AccessoryIdentityImportProblem? = nil,
        stored: Bool = false
    ) {
        self.chosen = chosen
        self.problem = problem
        self.stored = stored
    }

    /// 还差哪几样。
    public var lacking: [AccessoryIdentityPart] {
        AccessoryIdentityPart.allCases.filter { !chosen.contains($0) }
    }
}

/// 界面导入、更换、移除配件证书用的口子。实现在碰证书字节的那一层；组合根没接这件事时界面拿不到它，
/// 导入的入口就不出现。
///
/// 界面只把用户选中的文件的地址交进来，自己不读、不拷、不存；拿回去的只有上面那几个类别。
public protocol AccessoryIdentityImporting: Sendable {
    /// 收进用户这一次选的文件：一个或几个，也可以是一个 zip / tar（由实现解开）。可以分几次给；两样凑齐、
    /// 验过了就存，回 `stored`。已经导入过一套的，存好的那一刻换掉旧的；没存成不动旧的。
    ///
    /// 地址是系统的文件选择给的、带访问范围的那一种（文件留在原处，没有拷进 App）：读之前开始访问、读完结束
    /// 访问、读的时候带上限，都在实现这一头。认不出的文件不要，也不算不对——除非这一次一个都认不出。
    func add(files: [URL]) async -> AccessoryIdentityImportOutcome
    /// 丢掉还没凑齐的那一部分（离开设置页、取消、App 退到后台）。
    func discardDraft() async
    /// 移除已导入的那一套。成了为 true。
    func remove() async -> Bool
}
