import CastLinkCore
import Foundation

/// 最近一个关键帧和它之后的每一帧画面，在手里留一小段：这段时间里连上的观众从它接上，不向内容源要关键帧。
///
/// 为什么：内容源是车载界面时，每要一次关键帧手机就把编码器拆了重建——几十毫秒不出帧，**所有**观众的画面要
/// 0.7–2.3 秒才清楚回来。三位观众 1.3 秒里先后连上就是三次（真机上见过）。
/// 刚才那个关键帧和它之后的每一帧都还在手里的话，后来的观众从它解起就行，手机那头一次都不用多要；而且它
/// 当场就有画面，不用等手机把关键帧做出来。
///
/// 留多少：
/// - **时间**：关键帧到了之后 `maximumAgeMicros`（2 秒）以内。再久，晚来的观众要从越来越旧的画面一路解过来，
///   解的工夫里又落后了。
/// - **字节**：一共不超过 `maximumBytes`（768 KB）——观众拥塞门（`ViewerCongestionGate.highWater`，1 MiB）的
///   四分之三。这一段是一口气放进新观众的发送队列的，超过拥塞门它当场被判「收不动」、清队、回头还得要关键帧，
///   比不留还糟；留出的四分之一是给紧跟着来的现场帧（真手机的关键帧最大见过 103 KB）和 MSE 那一路每帧的包头的。
///   画面动着的时候先到的是这一样：按真手机 1080p 录得的多组码流样本（多为动态画面），
///   关键帧之后 1 秒里来的字节中位 426 KB、最大 778 KB（768 KB 以内的 98%），2 秒里中位 789 KB、最大
///   1334 KB（768 KB 以内的 47%）——动着时这一段多半留一秒出头，静着时留满 2 秒。
/// - **帧数**：不超过 `maximumFrames`——接收页「解码积压」那道门（300 帧）的一半，只是保险（真手机 2 秒里最多
///   见过 115 帧），平常先到的是上面两样。
///
/// 过了、超了就整段不留，等下一个关键帧：中间少一帧这一段就接不上，没有「留一部分」这回事。
///
/// 纯状态，无 I/O、无时钟：时刻由调用方给（微秒，和各观众会话用的是同一个来源）。
struct BrowserJoinBacklog: Sendable {
    static let maximumAgeMicros: Double = 2_000_000
    static let maximumBytes = ViewerCongestionGate.highWater / 4 * 3
    static let maximumFrames = 150

    /// 给新观众的那一段。
    struct Segment: Sendable {
        /// 第一帧是关键帧（自带参数集），之后一帧不缺。
        let frames: [VideoFrame]
        /// 这一段最后一帧的序号：之后轮到这位观众的现场帧里，序号不大于它的都已经在这一段里了。
        let through: Int
        let bytes: Int
        /// 这一段的关键帧是多久以前到的。
        let ageMicros: Double
    }

    private var frames: [VideoFrame] = []
    /// 手里这一段现在占多少字节（不留的时候是 0）。
    private(set) var keptBytes = 0
    private var startedMicros: Double = 0
    /// 发下去的画面的序号：从 1 起，每帧加一；这一段留没留着都照数。
    private(set) var sequence = 0

    /// 来了一帧要发下去的画面（规范化过的：关键帧自带参数集）。返回它的序号。
    mutating func push(_ frame: VideoFrame, nowMicros: Double) -> Int {
        sequence += 1
        if frame.keyframe {
            frames = [frame]
            keptBytes = frame.annexB.count
            startedMicros = nowMicros
            if keptBytes > Self.maximumBytes { drop() }
        } else if !frames.isEmpty {
            // 过了时限的也当场放手，不等有人来取：之后再没人连上的话，这一段白占着。
            if nowMicros - startedMicros > Self.maximumAgeMicros
                || keptBytes + frame.annexB.count > Self.maximumBytes
                || frames.count >= Self.maximumFrames
            {
                drop()
            } else {
                frames.append(frame)
                keptBytes += frame.annexB.count
            }
        }
        return sequence
    }

    /// 现在连上的观众接不接得上：接得上就给出这一段。
    mutating func segment(nowMicros: Double) -> Segment? {
        guard !frames.isEmpty else { return nil }
        let age = nowMicros - startedMicros
        guard age <= Self.maximumAgeMicros else {
            drop()
            return nil
        }
        return Segment(frames: frames, through: sequence, bytes: keptBytes, ageMicros: max(0, age))
    }

    private mutating func drop() {
        frames = []
        keptBytes = 0
    }
}
