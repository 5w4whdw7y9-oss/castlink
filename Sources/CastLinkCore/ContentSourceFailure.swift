import Foundation

/// 内容源这一头的失败：开始不了，或者一帧画面都没出就结束了。界面说成「投屏内容未能开始」。
///
/// 各个内容源有自己的错误类型，上层的失败归因不认识它们（实验性的源还能整块裁掉）。源的错误类型遵循这个
/// 协议，失败就归到内容源头上，而不是「未知错误」；细节（`String(describing:)`）照旧只进诊断。
///
/// 源 `start` 时往外抛的错要是自己的这一种，不要把底下的传输错误原样抛出来：上层会把它当成接收端那一头的
/// 事（「无法访问车机」），而出事的其实是手机自己。
public protocol ContentSourceFailure: Error {
    /// 起不来的原因里，用户下一步该做的事不一样的那几种——和「没出画面就结束」用的是同一套说法
    /// （`ProjectionSource.endingBeforeFirstPicture()`）。说不出来就是 nil（默认），界面给笼统的一句。
    var endingBeforeFirstPicture: ContentSourceEnding? { get }
}

extension ContentSourceFailure {
    public var endingBeforeFirstPicture: ContentSourceEnding? { nil }
}

/// 没有自己的错误类型的内容源用这个；「起来了却没出过画面」由上层在内容源结束时判。
public enum ContentSourceError: ContentSourceFailure, Sendable, Equatable {
    /// 开始的条件不具备。`reason` 只进诊断（按 `ErrorDigest` 的规矩：别往里拼密钥、证书、报文内容）。
    case unavailable(String)
    /// 起来了，但一帧画面都没出就自己结束了。
    case endedBeforeFirstPicture
}

/// 出过画面之后内容源自己结束、而且不是正常结束时，它自己知道的原因（`ProjectionSource.endingAfterPicture()`）。
///
/// 帧流不带错误，上层只看得到「内容源结束了」，不问的话会当成投完了。和 `ContentSourceEnding` 分开：
/// 那一种说的都是「这次投屏根本没开始」，这一种是投着投着断了，界面的说法不一样。
/// 只是几个固定的值，不带文字：它会进诊断。
public enum ContentSourceInterruption: Sendable, Equatable, CaseIterable {
    /// 手机断开了车载界面（投着的时候网络闪了一下、系统自己收了会话），再请了几次、等到时限都没有连回来。
    /// 用户可以试：确认手机连着 Wi‑Fi，然后重试。
    case phoneDidNotReturn
}

/// 内容源一帧画面都没出就结束时，它自己知道的原因：起来之后结束的由 `ProjectionSource.endingBeforeFirstPicture()`
/// 说，`start` 就抛错的由那个错误说（`ContentSourceFailure.endingBeforeFirstPicture`）。
///
/// 帧流不带错误，上层只看得到「没出画面就结束了」，给用户的只能是笼统的一句；真机上手机没有来连的那几遍，
/// 界面建议的是「确认配件证书可用」，而证书恰恰已经验过了。按「用户下一步该做什么不一样」分；
/// 分不出来的、用户自己修不了又说不出更多的，不要硬归到相近的一项上，答 nil。
/// 只是几个固定的值，不带文字：它会进诊断。
public enum ContentSourceEnding: Sendable, Equatable, CaseIterable {
    /// 认证、识别都过了，连接请求也发出去了，手机始终没有连过来（一条连接都没有）。
    /// 用户可以试：填上手机连着的 Wi‑Fi 的名称和密码、关开一次 Wi‑Fi。
    case phoneDidNotConnect
    /// 认证、识别都过了，手机系统却一直不说「车载界面可用」。用户可以试：确认 Siri 开着、没有限制车载界面。
    case carPlayNotOffered
    /// 手机系统没有把配件链路打开：一个字节都没来。用户可以试：把 App 划掉重开、重启手机。
    case accessoryLinkNotOpened
    /// 配件身份没被手机接受：认证被拒、证书文件用不了、认证走到一半没了下文。只有这一项和证书有关；
    /// 识别报文被拒不算（那是我们报文的问题，不是证书的）。
    case identityRejected
    /// 手机连过来了，但配对、验证、出画面没有走完。用户自己修不了：导出诊断。
    case stalledAfterPhoneConnected
    /// 手机没有可用的本机地址（没连 Wi‑Fi、也没开个人热点），手机的系统没处来连。还没开始就知道了。
    /// 用户可以试：连上 Wi‑Fi，或者打开个人热点。
    case phoneHasNoLocalNetwork
    /// App 里没有可用的配件身份：安装包里没带，用户也没导入。和 `identityRejected` 不是一回事——
    /// 那是手机不认，这是根本没有；还没开始就知道了。
    case identityMissing
    /// 配件身份是有的（用户导入过），可这一刻取不出来：存着它的地方读不了（重启之后还没解锁过手机之类）。
    /// 和 `identityMissing` 分开，是因为用户下一步该做的不一样——这一种等一等、解锁手机再试就好，
    /// 不该叫他重新导入；还没开始就知道了。
    case identityUnreadable
    // 下面三项把「手机没有连过来」里和 Wi‑Fi 有关的情形单分出来（实车上这一类失败几乎
    // 都是这几种）：系统不会告诉我们「Wi‑Fi 连不上」，但内容源从本机 Wi‑Fi 的动静看得出来，用户下一步该
    // 改的东西也不一样。哪种动静归哪一项由内容源定。
    /// 把带 Wi‑Fi 名称和密码的请求发给手机之后，手机在观察窗内（默认 1.5 秒）离开了原来连着的 Wi‑Fi，
    /// 经复核窗（默认 8 秒）仍未回网且未接入控制口（或开投前已识别到当前网段与该热点历史网段不同）：
    /// 保存的车机热点名称不是手机当前所连网络。无需等满 45 秒控制连接时限即结束。
    /// 用户该做：把车机热点名称改成手机现在连着的那一个。
    case wifiNameMismatch
    /// 报了 Wi‑Fi，手机没能连上它（重新连 Wi‑Fi 之后一直没回来，或者名称对、系统始终不来连）。多半是密码
    /// 不对或没填，但说不死——名称密码都对、系统这一次就是没来的也落在这里。用户该做：核对该车机保存的热点密码。
    case wifiCredentialsFailed
    /// 手机原本就在车机热点上，为触发系统刷新车载标记而由本 App 主动断开 Wi‑Fi 重连后，等满长时限（55 秒）
    /// 仍未自动连回（实车上遇到过）。与 `wifiCredentialsFailed` 分开，不误导为密码必错。
    case wifiRejoinTimedOut
    /// 手机原本就在车机热点上，主动断开 Wi‑Fi 重连后已回到同一车机网段（`wifiBack=1 sameSubnet=1`），但等满
    /// 长时限（55 秒）手机仍未连回投屏控制口。与 `wifiRejoinTimedOut` 分开：
    /// 此时手机已经回到热点上，不再让用户去系统「设置 › 无线局域网」里重新连接热点。
    case wifiRejoinedWithoutConnection
    /// 没报 Wi‑Fi、手机靠自己的个人热点（车机连在手机热点上），手机始终没有连过来。和 `phoneDidNotConnect`
    /// 分开，是因为这种形态下系统往往不发起连接（目前尚未验通），用户该换的
    /// 是连法，不是 Wi‑Fi 的名称密码。
    case phoneDidNotConnectOnHotspot
}
