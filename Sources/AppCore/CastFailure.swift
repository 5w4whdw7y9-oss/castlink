import CastLinkCore
import CastLinkPorts
import Foundation

/// 投屏走到哪一步出的问题。连接向导按它指给用户看。
public enum CastStage: Sendable, Equatable {
    /// 找接收端。
    case discovery
    /// 建立网络连接。
    case link
    /// 握手、配对、鉴权。
    case handshake
    /// 协商画面格式。
    case negotiation
    /// 出画面之后。
    case media
}

/// 一次投屏失败的归因：哪一步、什么原因。界面把它翻成给用户看的话；`detail` 只进诊断日志。
public struct CastFailure: Sendable, Equatable {
    /// 名字会进诊断（`cast.end reason=`），「投屏记录」又按名字读回来：改名等于改记录的格式。
    public enum Reason: Sendable, Equatable, CaseIterable {
        case localNetworkPermissionDenied
        /// 连不上：对端没在听，或网络不通。
        case receiverUnreachable
        /// 本机要监听的端口已经被占着。多半是手机上另一个投屏应用在后台占着同一组端口：关掉它才行。
        /// 宿明确报「端口开不起来、是被占着」（`SinkConnectError.localPortUnavailable`，亿连宿重试过才报），
        /// 或者宿把传输层的「本地地址已被占用」原样抛了上来（CarLife、车机浏览器的宿是这样），都归到这里；
        /// 监听口因为别的原因开不起来仍算「连不上」。
        case localPortInUse
        /// 对端没有应答。
        case receiverNotResponding
        /// 对端答应了连接的邀请，却一条连接都没有连回来。亿连车机认为上一次会话还连着时就是这样：
        /// 邀请照单答应，但不执行。用户在车机上退出再打开投屏应用就能解决。
        case receiverDidNotCallBack
        /// 连接断了。
        case connectionLost
        /// 对端拒绝了我们（邀请、配对或鉴权）。
        case rejectedByReceiver
        /// 接收端自己的软件没有激活，它查完授权就把连接断了（亿连车机弹「软件尚未激活」）。
        /// 手机这边解决不了，重试也没有用；「请在车机上确认提示」那种建议对它是错的，所以单列。
        case receiverNotActivated
        /// 双方谈不拢画面格式。
        case formatNotSupported
        /// 编码器用不了。
        case encoderUnavailable
        /// 对端发来的数据不合协议。
        case protocolViolation
        /// 投屏内容没能开始：内容源起不来（开始的条件不具备），或者起来了却一帧画面都没出就结束了，
        /// 而且说不出下面那几种更具体的原因。
        case contentDidNotStart
        // 下面五项、再加后面 Wi‑Fi 的三项：内容源没出画面就结束了，并且它自己说得出原因（`ContentSourceEnding`，
        // 名字和它一一对应）。分开是因为用户下一步该做的事不一样。
        /// 手机始终没有连过来。可以试：填上手机连着的 Wi‑Fi 的名称和密码、关开一次 Wi‑Fi。
        case phoneDidNotConnect
        /// 手机系统一直不提供车载界面。可以试：确认 Siri 开着、没有限制车载界面。
        case carPlayNotOffered
        /// 手机系统没有把配件链路打开。可以试：把 App 划掉重开、重启手机。
        case accessoryLinkNotOpened
        /// 配件身份没被手机接受。只有这一项和证书有关。
        case identityRejected
        /// 手机连过来了，但没能走到出画面。用户自己修不了：导出诊断。
        case stalledAfterPhoneConnected
        // 下面两项：内容源还没开始就知道起不来，并且说得出原因（`ContentSourceFailure.endingBeforeFirstPicture`）。
        /// 手机没有可用的本机地址。可以试：连上 Wi‑Fi，或者打开个人热点。
        /// 一开始就没有网络、等到时限也没来（`SessionCoordinator.LinkNeverCameUp`）也归这一项。
        case phoneHasNoLocalNetwork
        /// App 里没有可用的配件身份（不是手机不认，是根本没有）。
        case identityMissing
        /// 配件身份是有的，这一刻取不出来（存着它的地方读不了）。可以试：解锁手机后重试；不用重新导入。
        case identityUnreadable
        // 下面三项：「手机没有连过来」里和 Wi‑Fi 有关的情形，见 `ContentSourceEnding`
        // 里同名的三项。
        /// 保存的车机热点不是手机现在连着的那个（请求一发出去手机就离开了原来的 Wi‑Fi）。该做：改成现在连着的。
        case wifiNameMismatch
        /// 手机没能连上保存的车机热点，多半是密码不对或没填。该做：核对密码。
        case wifiCredentialsFailed
        /// 手机原本就在车机热点上，App 主动断开 Wi‑Fi 重连后等满长时限仍未自动连回。
        case wifiRejoinTimedOut
        /// 手机原本就在车机热点上，断开重连后已回到同一车机网段，但等满长时限仍未连回投屏控制口。
        case wifiRejoinedWithoutConnection
        /// 没报 Wi‑Fi、车机连在手机的个人热点上，手机始终没有连过来。该做：换连法（手机去连车机的热点）。
        case phoneDidNotConnectOnHotspot
        /// 出过画面之后手机断开了车载界面，没有再连回来（`ContentSourceInterruption.phoneDidNotReturn`）。
        /// 可以试：确认手机连着 Wi‑Fi，然后重试。
        case phoneDidNotReturn
        /// 带着热点去连、车机这一回哪里都没露面——没在网络上找到它，蓝牙里也没听到——而没连成（手机没连上
        /// 存着的热点、手机连着别的网络、等不来车机，都算）：多半是人不在车旁边、车机没开。不说热点有问题：
        /// 存着的那一份多半是对的，说了叫人去改。由控制器在收场时照「它露没露面」换上（`CastController`）。
        case carNotFound
        case unknown

        /// 过一会儿可能自己就好的那几种——车机还没准备好、网络刚起来、连接闪了一下：控制器隔一会儿自动再试
        /// （`CastController.autoRetryDelays`）。别的不自动再试：要用户先做点什么（改热点、换证书、给权限、在
        /// 车机上处理）的，再试也一样；热点对不上的那几种每试一次还要把手机从车机的网络上断开一次。说不出
        /// 原因的两种（`contentDidNotStart`、`unknown`）拿不准，照不试算。
        public var mayPassByItself: Bool {
            switch self {
            case .receiverUnreachable, .receiverNotResponding, .receiverDidNotCallBack, .connectionLost,
                .phoneDidNotConnect, .stalledAfterPhoneConnected, .phoneDidNotReturn:
                return true
            case .localNetworkPermissionDenied, .localPortInUse, .rejectedByReceiver, .receiverNotActivated,
                .formatNotSupported, .encoderUnavailable, .protocolViolation, .contentDidNotStart,
                .carPlayNotOffered, .accessoryLinkNotOpened, .identityRejected, .phoneHasNoLocalNetwork,
                .identityMissing, .identityUnreadable, .wifiNameMismatch, .wifiCredentialsFailed,
                .wifiRejoinTimedOut, .wifiRejoinedWithoutConnection, .phoneDidNotConnectOnHotspot,
                .carNotFound,
                .unknown:
                return false
            }
        }

        /// 因为这种原因没成之后，那一台按着不自动连要按到用户自己动手（`CastController` 里按在内存里的那一格）：
        /// 要他先做点什么才好得了的那几种——热点名称对不上、密码多半不对（每试一次手机被从原来的网络上拉下来
        /// 一回）、车机上没激活、证书的三种（证书拿得出来了另有放开的那一手）。别的原因只按一阵
        /// （`CastController.idleLongEnoughToRearm`），到点照旧自动连：手机当时没有网络、等不来车机、说不出
        /// 原因的……下一次上车多半就好了，不该因为上一次没成一直不连。
        public var holdsAutoConnectUntilTheUserActs: Bool {
            switch self {
            case .wifiNameMismatch, .wifiCredentialsFailed, .receiverNotActivated, .identityRejected,
                .identityMissing, .identityUnreadable:
                return true
            case .localNetworkPermissionDenied, .receiverUnreachable, .localPortInUse, .receiverNotResponding,
                .receiverDidNotCallBack, .connectionLost, .rejectedByReceiver, .formatNotSupported,
                .encoderUnavailable, .protocolViolation, .contentDidNotStart, .phoneDidNotConnect,
                .carPlayNotOffered, .accessoryLinkNotOpened, .stalledAfterPhoneConnected,
                .phoneHasNoLocalNetwork, .wifiRejoinTimedOut, .wifiRejoinedWithoutConnection,
                .phoneDidNotConnectOnHotspot, .phoneDidNotReturn, .carNotFound, .unknown:
                return false
            }
        }

        /// 车机这一回哪里都没露面时，这种原因说的其实是「没找到车机」（`carNotFound`）：热点连不上、名称对
        /// 不上、等不来车机的那几种。证书、权限、端口这些出在手机这一头的不算。
        public var isWhatAnAbsentCarLooksLike: Bool {
            switch self {
            // `phoneHasNoLocalNetwork`：带着热点去连、手机离开了原来的网络又没连上车机的，等满了就是这一种。
            case .receiverUnreachable, .receiverNotResponding, .receiverDidNotCallBack, .phoneDidNotConnect,
                .wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
                .wifiRejoinedWithoutConnection,
                .phoneHasNoLocalNetwork:
                return true
            case .localNetworkPermissionDenied, .localPortInUse, .connectionLost, .rejectedByReceiver,
                .receiverNotActivated, .formatNotSupported, .encoderUnavailable, .protocolViolation,
                .contentDidNotStart, .carPlayNotOffered, .accessoryLinkNotOpened, .identityRejected,
                .stalledAfterPhoneConnected, .identityMissing, .identityUnreadable,
                .phoneDidNotConnectOnHotspot, .phoneDidNotReturn, .carNotFound, .unknown:
                return false
            }
        }

        /// 这次投屏根本没能开始（接收端上一直没有画面）：标题说「未能开始」，不说「已中断」。
        public var meansCastNeverStarted: Bool {
            switch self {
            case .contentDidNotStart, .phoneDidNotConnect, .carPlayNotOffered, .accessoryLinkNotOpened,
                .identityRejected, .stalledAfterPhoneConnected, .phoneHasNoLocalNetwork, .identityMissing,
                .identityUnreadable, .wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
                .wifiRejoinedWithoutConnection, .phoneDidNotConnectOnHotspot, .carNotFound:
                return true
            case .localNetworkPermissionDenied, .receiverUnreachable, .localPortInUse, .receiverNotResponding,
                .receiverDidNotCallBack, .connectionLost, .rejectedByReceiver, .receiverNotActivated,
                .formatNotSupported, .encoderUnavailable, .protocolViolation, .phoneDidNotReturn, .unknown:
                return false
            }
        }

        /// 内容源自己说的原因对应的那一项。
        public init(_ ending: ContentSourceEnding) {
            switch ending {
            case .phoneDidNotConnect: self = .phoneDidNotConnect
            case .carPlayNotOffered: self = .carPlayNotOffered
            case .accessoryLinkNotOpened: self = .accessoryLinkNotOpened
            case .identityRejected: self = .identityRejected
            case .stalledAfterPhoneConnected: self = .stalledAfterPhoneConnected
            case .phoneHasNoLocalNetwork: self = .phoneHasNoLocalNetwork
            case .identityMissing: self = .identityMissing
            case .identityUnreadable: self = .identityUnreadable
            case .wifiNameMismatch: self = .wifiNameMismatch
            case .wifiCredentialsFailed: self = .wifiCredentialsFailed
            case .wifiRejoinTimedOut: self = .wifiRejoinTimedOut
            case .wifiRejoinedWithoutConnection: self = .wifiRejoinedWithoutConnection
            case .phoneDidNotConnectOnHotspot: self = .phoneDidNotConnectOnHotspot
            }
        }
    }

    public let stage: CastStage
    public let reason: Reason
    public let detail: String

    public init(stage: CastStage, reason: Reason, detail: String) {
        self.stage = stage
        self.reason = reason
        self.detail = detail
    }

    /// 内容源一帧画面都没出就自己结束了。
    /// - Parameter ending: 源自己说的原因（`ProjectionSource.endingBeforeFirstPicture()`）；说不出来时为 nil，
    ///   归到笼统的「投屏内容未能开始」。`detail` 两种情况一样，诊断里靠 `reason` 区分。
    public static func sourceEndedBeforeFirstPicture(_ ending: ContentSourceEnding?) -> CastFailure {
        CastFailure(
            stage: .media, reason: ending.map(Reason.init) ?? .contentDidNotStart,
            detail: ErrorDigest.of(ContentSourceError.endedBeforeFirstPicture))
    }

    /// 内容源出过画面之后自己结束了，而且它说这不是正常结束。
    public static func sourceInterrupted(_ interruption: ContentSourceInterruption) -> CastFailure {
        let reason: Reason
        switch interruption {
        case .phoneDidNotReturn: reason = .phoneDidNotReturn
        }
        return CastFailure(stage: .media, reason: reason, detail: "ContentSourceInterruption.\(interruption)")
    }

    /// 给一个错误归因。
    /// - Parameter afterConnected: 出错时是否已经连上（握手与协商都过了）。同一个错误在连上之前和之后
    ///   意味着不同的阶段，比如「连接断了」。
    public static func diagnose(_ error: any Error, afterConnected: Bool) -> CastFailure {
        let detail = ErrorDigest.of(error)
        let early: CastStage = afterConnected ? .media : .handshake
        func failure(_ stage: CastStage, _ reason: Reason) -> CastFailure {
            CastFailure(stage: stage, reason: reason, detail: detail)
        }
        switch error {
        case let error as ServiceDiscoveryError:
            return failure(.discovery, error == .permissionDenied ? .localNetworkPermissionDenied : .unknown)
        case let error as TransportError:
            switch error {
            case .refused:
                return failure(afterConnected ? .media : .link, .receiverUnreachable)
            // 「本地地址已被占用」说的是手机自己这一头：要听的端口被占着（多半是手机上另一个投屏应用）。
            // 不是连不上接收端——归到「连不上」的话，给用户的建议是去查手机和车机在不在同一个网络，查不出什么。
            case .addressInUse:
                return failure(afterConnected ? .media : .link, .localPortInUse)
            case .timedOut: return failure(afterConnected ? .media : .link, .receiverNotResponding)
            case .closed: return failure(afterConnected ? .media : .link, .connectionLost)
            }
        case let error as ProtocolError:
            switch error {
            case .authenticationFailed: return failure(.handshake, .rejectedByReceiver)
            case .negotiationFailed: return failure(.negotiation, .formatNotSupported)
            case .timedOut: return failure(early, .receiverNotResponding)
            case .closed: return failure(early, .connectionLost)
            case .malformed, .limitExceeded: return failure(early, .protocolViolation)
            }
        case let error as SinkConnectError:
            switch error {
            // 端口开不起来的原因宿还分不出来（被别的投屏应用占着，还是没有权限、没有可用网卡）：
            // 仍归到「连不上」。等传输层能单独报「地址已被占用」，再给它专门的原因。
            case .localPortUnavailable(_, let inUse):
                return failure(
                    afterConnected ? .media : .link, inUse ? .localPortInUse : .receiverUnreachable)
            // 不看时机：重连时遇到的也是握手这一步的事。
            case .invitedButNoCallback: return failure(.handshake, .receiverDidNotCallBack)
            // 不看时机：车机每次连上来都先查授权，查完就断。
            case .receiverNotActivated: return failure(.handshake, .receiverNotActivated)
            }
        // 一开始就没有网络，等到时限也没来（编排器首连之前）：手机没连上 Wi‑Fi、也没开热点。
        case is SessionCoordinator.LinkNeverCameUp:
            return failure(.link, .phoneHasNoLocalNetwork)
        // 蓝牙上听到的车机：手机连上了它的 Wi‑Fi，可在网络上没找到它（车机上的投屏应用没开着）。眼下归在
        // 「连不上车机」里；这条路有了界面入口时再给它单独的说法。
        case is SessionCoordinator.PeerNotLocated:
            return failure(.link, .receiverUnreachable)
        case is VideoEncoderError:
            return failure(.media, .encoderUnavailable)
        // 不看时机：接收端已经连上、格式也谈好了，卡在内容这一头。源说得出是哪一种的按它说的归。
        case let error as any ContentSourceFailure:
            return failure(.media, error.endingBeforeFirstPicture.map(Reason.init) ?? .contentDidNotStart)
        default:
            return failure(early, .unknown)
        }
    }
}

extension BluetoothCarConnection.Failure {
    /// 控制器自己经蓝牙向车机要热点、因为这种原因没要到之后，过一会儿再要一遍可能就要到了：听到了连不上、
    /// 整件事到点了、半路断了。和投屏没成之后的自动再试是同一轮、同一个数（`CastController.autoRetryDelays`）。
    /// 别的不按秒再试：没听到车机的再连一遍也是听不到，等它被听到；其余几种要人先做点什么（把配对点完、
    /// 换一种连法、打开蓝牙或者给权限、在车机上处理），再试也一样。
    public var mayPassByItself: Bool {
        switch self {
        case .carNotReached, .timedOut, .interrupted:
            return true
        case .bluetoothUnavailable, .carNotHeard, .pairingNotCompleted, .carDoesNotSupport, .carRefused,
            .carWantsPhoneHotspot, .noNetworkGiven:
            return false
        }
    }
}
