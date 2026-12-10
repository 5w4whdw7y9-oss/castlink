import CastLinkPorts
import Foundation

/// 视频编码。定义在 `CastLinkPorts`（编码器端口要用），这里转出同名别名。
public typealias VideoCodec = CastLinkPorts.VideoCodec

/// 一帧已编码视频（Annex-B 访问单元）。定义在 `CastLinkPorts`，这里转出同名别名。
public typealias VideoFrame = CastLinkPorts.VideoFrame

/// 一帧音频。
public struct AudioFrame: Sendable, Equatable {
    /// `.pcm` 在整个项目里只有一种排法：16 位小端有符号整数、各声道交错。
    /// 别的排法（大端、浮点、每声道一段）先经 `PCMConverter` 换成它，再装进来。
    public enum Encoding: Sendable, Equatable { case pcm, opus, aac }
    public let encoding: Encoding
    public let payload: Data
    public let ptsNanos: Int64
    public let sampleRate: Int
    public let channels: Int

    /// 这一帧属于哪一路声音。
    ///
    /// 有的内容源同时出好几路声音，各有各的采样率和声道数（车载界面：音乐是一路，提示音是另一路），它们在
    /// 帧流里是穿插着来的。接收端要按路分开处理——当成一路接着放，格式对不上的那一路会变调。
    /// 分法照车载界面协议里流的类型号（100 / 101 / 102），名字也用它的；每一路上手机实际放什么，没有实测过。
    /// 只出一路声音的源不用管，默认就是 `main`。
    public enum Lane: Sendable, Equatable, Hashable, CaseIterable {
        /// 主声音。只出一路声音的源出的都是它；车载界面里是类型号 100 的那一路。
        case main
        /// 另一路，可以和别的叠着响。车载界面里是类型号 101。
        case alternate
        /// 高质量的那一路（协议里叫 main high）。车载界面里是类型号 102。
        case mainHigh
    }
    public let lane: Lane

    public init(
        encoding: Encoding, payload: Data, ptsNanos: Int64, sampleRate: Int, channels: Int, lane: Lane = .main
    ) {
        self.encoding = encoding
        self.payload = payload
        self.ptsNanos = ptsNanos
        self.sampleRate = sampleRate
        self.channels = channels
        self.lane = lane
    }

    /// 同一帧，标成另一路。内容源把一路解出来的帧放进帧流之前用它盖上是哪一路。
    public func onLane(_ lane: Lane) -> AudioFrame {
        AudioFrame(
            encoding: encoding, payload: payload, ptsNanos: ptsNanos, sampleRate: sampleRate,
            channels: channels,
            lane: lane)
    }
}

/// 正在播放的曲目信息（对应亿连媒体信息与封面协议字段）。
/// 内容源产出，宿侧按各自协议推给车机屏显示。
public struct NowPlayingInfo: Sendable, Equatable {
    /// 播放状态（0 停止 / 1 播放 / 2 暂停，具体枚举随协议）。
    public var status: Int
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String
    /// 曲目总长（毫秒）。
    public var lengthMillis: Int
    /// 分页/序号（部分车机用）。
    public var page: Int
    /// 可选专辑封面：图片格式标记 + 原始字节（如 JPEG/PNG）。
    public var coverFormat: Int?
    public var coverData: Data?

    public init(
        status: Int = 1, title: String = "", artist: String = "", album: String = "",
        albumArtist: String = "", lengthMillis: Int = 0, page: Int = 0,
        coverFormat: Int? = nil, coverData: Data? = nil
    ) {
        self.status = status
        self.title = title
        self.artist = artist
        self.album = album
        self.albumArtist = albumArtist
        self.lengthMillis = lengthMillis
        self.page = page
        self.coverFormat = coverFormat
        self.coverData = coverData
    }
}

/// 导航 HUD 信息（对应亿连导航 HUD 协议字段）。
/// 源侧（导航 app / CarPlay）产出，宿侧按各自协议推给车机仪表/屏显示转向指示。
public struct NavHudInfo: Sendable, Equatable {
    /// 导航状态枚举值。
    public var status: Int
    /// 转向图标枚举值（直行/左转/右转/掉头/环岛…）。
    public var naviIcon: Int
    /// 车头朝向（度）。
    public var carDirection: Int
    public var currentRoad: String
    public var nextRoad: String
    /// 当前路段剩余距离（米）/时间（秒）。
    public var roadRemainingDistance: Int
    public var roadRemainingTime: Int
    /// 到目的地剩余距离（米）/时间（秒）。
    public var destinationRemainingDistance: Int
    public var destinationRemainingTime: Int
    /// 预计到达时间（毫秒时间戳）与时区串。
    public var arriveTime: Int
    public var arriveTimeZone: String
    /// 电子眼（测速/摄像头）类型、距离（米）、限速。
    public var cameraType: Int
    public var cameraDistance: Int
    public var cameraSpeed: Int

    public init(
        status: Int = 0, naviIcon: Int = 0, carDirection: Int = 0,
        currentRoad: String = "", nextRoad: String = "",
        roadRemainingDistance: Int = 0, roadRemainingTime: Int = 0,
        destinationRemainingDistance: Int = 0, destinationRemainingTime: Int = 0,
        arriveTime: Int = 0, arriveTimeZone: String = "",
        cameraType: Int = 0, cameraDistance: Int = 0, cameraSpeed: Int = 0
    ) {
        self.status = status
        self.naviIcon = naviIcon
        self.carDirection = carDirection
        self.currentRoad = currentRoad
        self.nextRoad = nextRoad
        self.roadRemainingDistance = roadRemainingDistance
        self.roadRemainingTime = roadRemainingTime
        self.destinationRemainingDistance = destinationRemainingDistance
        self.destinationRemainingTime = destinationRemainingTime
        self.arriveTime = arriveTime
        self.arriveTimeZone = arriveTimeZone
        self.cameraType = cameraType
        self.cameraDistance = cameraDistance
        self.cameraSpeed = cameraSpeed
    }
}

/// 流控制/元信息。
public struct StreamMeta: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case formatChanged(width: Int, height: Int, fps: Int)
        case orientation(Orientation)
        case nowPlaying(NowPlayingInfo)
        case navigation(NavHudInfo)
        case teardown
    }
    public let kind: Kind
    public init(_ kind: Kind) { self.kind = kind }
}

public enum Orientation: Sendable, Equatable {
    case portrait, landscapeLeft, landscapeRight, portraitUpsideDown
}

/// 源与宿之间流动的唯一「货币」。
public enum MediaFrame: Sendable, Equatable {
    case video(VideoFrame)
    case audio(AudioFrame)
    case meta(StreamMeta)
}
