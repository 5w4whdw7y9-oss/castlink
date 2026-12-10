import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 真车机在意、而手机这头可能做错的那些事，写成一条一条可以单独检验的规则。虚拟车机（和用例里别的
/// 「车机」替身）照着它判：不合规矩的就照真车的反应来，并留一句人看得懂的话说明哪里不对。
///
/// 依据是真车机投屏应用的行为，一部分在测试台上对着真接收端实测过。
/// 这里不照搬手机这头的实现去判对错——两份互相独立，才校对得出东西。
public enum EasyConnCarRules {
    // MARK: 时限与节拍

    /// 握手期车机每发一条请求只等这么久，等不到就握手失败、拆连接。
    public static let handshakeReplyTimeout = TimeSpan.seconds(1)
    /// 运行期 C2P、控制口、视频口上，车机等一个应答最多这么久（每次读 1 秒、连着 10 次读不到算断）。
    /// 视频口实测是 10.08 秒。P2C 那一条上车机只收不问，空闲多久都不断。
    public static let runtimeReplyTimeout = TimeSpan.seconds(10)
    /// C2P 心跳（`0x70000000`，等 `0x70000001`）的间隔。
    public static let businessHeartbeatInterval = TimeSpan.seconds(3)
    /// 控制口心跳（`0x40`，等空体的 `0x41`）的间隔。
    public static let controlHeartbeatInterval = TimeSpan.seconds(1)
    /// 车机应用在 C2P 上轮询的间隔：自定义数据 `0x10600`（一段时间串）和联网能力 `0x10750`。
    public static let pollInterval = TimeSpan.seconds(2)
    /// 拉帧拿到空应答之后，车机歇这么久再拉下一次。
    public static let emptyFrameBackoff = TimeSpan.milliseconds(30)
    /// 「启动」（`0x70`）被答以 `0x7F05`（还没准备好）时，车机隔这么久重发，一共发这么多次。
    public static let startRetryDelay = TimeSpan.milliseconds(100)
    public static let startAttempts = 3

    // MARK: 命令

    /// 车机在 C2P 上发完不读应答的命令。手机要是回了，那一包会被当成下一条请求的应答，
    /// 此后每个应答都错一位。
    public static let oneWayBusinessCommands: Set<UInt32> = [0x102B0, 0x10310, 0x10320, 0x10330]

    /// 手机回「不支持」（`0x80000010`）后，仿真车机按正常可选能力处理、不再重复请求的命令集合。
    /// 其余请求收到「不支持」亦不拆会话，由调用方按需处理。
    public static let optionalBusinessCommands: Set<UInt32> = [
        0x103B0, 0x10690, 0x10700, 0x10740, 0x10750, 0x10760, 0x10770,
    ]

    /// 「不支持」的答复。
    public static let unsupportedReply: UInt32 = 0x8000_0010

    // MARK: 握手里每一步的应答

    /// 握手里车机发的一条业务口请求，手机的应答对不对。对返回 nil；不对返回原因——真车此时握手失败。
    ///
    /// - `0x10000` 必须答 `0x10001`；`0x20000` 必须答 `0x20001`。
    /// - `0x10010`（车机的设备与能力信息）必须答 `0x10011`，载荷得是一个 JSON 对象。
    /// - `0x10690`（握手末尾必发）答 `0x10691` 或「不支持」都行。
    /// - 别的请求：答「请求号 + 1」，或「不支持」。
    public static func handshakeReplyProblem(
        toBusinessRequest request: UInt32, reply: EasyConnFraming.Packet
    ) -> String? {
        let expected = request &+ 1
        switch request {
        case 0x10010:
            guard reply.command == expected else {
                return "\(hex(request)) 的应答是 \(hex(reply.command))，车机只认 \(hex(expected))"
            }
            guard (try? JSONSerialization.jsonObject(with: reply.body)) is [String: Any] else {
                return "\(hex(expected)) 的载荷不是 JSON 对象（\(reply.body.count) 字节）"
            }
            return nil
        case 0x10000, 0x20000:
            guard reply.command == expected else {
                return "\(hex(request)) 的应答是 \(hex(reply.command))，车机只认 \(hex(expected))"
            }
            return nil
        default:
            guard reply.command == expected || reply.command == unsupportedReply else {
                return "\(hex(request)) 的应答是 \(hex(reply.command))，应为 \(hex(expected)) 或「不支持」"
            }
            return nil
        }
    }

    /// 运行期车机在 C2P 上发的一条请求，手机的应答对不对。对返回 nil；不对返回原因。
    ///
    /// 车机只核对命令号：「请求号 + 1」算成功；「不支持」对那几条可选的命令是正常答复，对别的命令
    /// 车机记一条错误（不拆会话）——心跳除外，心跳答错了车机的心跳线程就此退出。
    /// 这里把「不支持」一律放行（它不伤会话），别的命令号一律算错：那多半是答串了位。
    public static func runtimeReplyProblem(
        toBusinessRequest request: UInt32, replyCommand: UInt32
    ) -> String? {
        if replyCommand == request &+ 1 { return nil }
        if request == 0x7000_0000 {
            return "C2P 心跳的应答是 \(hex(replyCommand))，车机只认 0x70000001（答错了它不再发心跳）"
        }
        if replyCommand == unsupportedReply { return nil }
        return "\(hex(request)) 的应答是 \(hex(replyCommand))，应为 \(hex(request &+ 1)) 或「不支持」"
    }

    /// 视频配置（控制口 `0x10`）的应答里手机报的码流宽高；应答不合规矩时给出原因。
    ///
    /// 车机要求命令号是 `0x11`、载荷不为空，从第 4–7 字节读宽高（各 2 字节小端）。不足 8 字节时它读到的
    /// 宽高是 0，解码器开不起来，这里也算不合规矩。第 8 字节非 0 表示手机要走扩展配置（车机接着发 `0x60`）。
    public static func videoConfigReply(
        _ reply: EasyConnFraming.Packet
    ) -> Result<(width: Int, height: Int, wantsExtendedConfig: Bool), RuleViolation> {
        guard reply.command == 0x11 else {
            return .failure(RuleViolation("视频配置（0x10）的应答是 \(hex(reply.command))，车机只认 0x11"))
        }
        guard reply.body.count >= 8 else {
            return .failure(
                RuleViolation("视频配置的应答（0x11）载荷只有 \(reply.body.count) 字节，读不出码流宽高（至少 8 字节）"))
        }
        let width = Int(EasyConnFraming.readLE(reply.body, 4, 2))
        let height = Int(EasyConnFraming.readLE(reply.body, 6, 2))
        guard width > 0, height > 0 else {
            return .failure(RuleViolation("视频配置的应答（0x11）报的码流尺寸是 \(width)×\(height)"))
        }
        let extended = reply.body.count >= 9 && reply.body[reply.body.startIndex + 8] != 0
        return .success((width, height, extended))
    }

    /// 控制口心跳（`0x40`）的应答对不对。车机固定只读 8 字节的包头、核对命令号是 `0x41`；
    /// 应答要是带了载荷，多出来的字节留在连接里，下一条控制报文就读错位。
    public static func controlHeartbeatReplyProblem(_ reply: EasyConnFraming.Packet) -> String? {
        guard reply.command == 0x41 else { return "控制口心跳（0x40）的应答是 \(hex(reply.command))，车机只认 0x41" }
        guard reply.body.isEmpty else {
            return "控制口心跳的应答（0x41）带了 \(reply.body.count) 字节载荷：车机只读 8 字节包头，多出来的会让下一条读错位"
        }
        return nil
    }

    /// 「启动」（控制口 `0x70`）的应答。
    public enum StartReply: Equatable, Sendable {
        /// `0x71`：成功，车机接着去连视频口。
        case started
        /// `0x7F05`：手机还没准备好。车机歇 `startRetryDelay` 再发，一共 `startAttempts` 次。
        case notReady
        /// 别的：握手失败。
        case failed(String)
    }

    public static func startReply(_ reply: EasyConnFraming.Packet) -> StartReply {
        switch reply.command {
        case 0x71: return .started
        case 0x7F05: return .notReady
        case 0x7F03:
            return .failed("启动（0x70）被拒绝（0x7F03，\(String(decoding: reply.body, as: UTF8.self))）")
        default: return .failed("启动（0x70）的应答是 \(hex(reply.command))，车机只认 0x71")
        }
    }

    // MARK: 画面

    /// 单帧画面的字节上限：`3 × 宽 × 高 / 2`（一帧未压缩画面的大小），宽高是手机在
    /// 视频配置的应答里报的。超过该上限的帧接收端无法处理，保守按 NV12 单帧大小限幅。
    public static func frameLimit(repliedWidth: Int, repliedHeight: Int) -> Int {
        3 * repliedWidth * repliedHeight / 2
    }

    /// 这一帧是不是超过了单帧大小上限。没超返回 nil。
    public static func oversizedFrameProblem(
        byteCount: Int, repliedWidth: Int, repliedHeight: Int
    ) -> String? {
        let limit = frameLimit(repliedWidth: repliedWidth, repliedHeight: repliedHeight)
        guard byteCount > limit else { return nil }
        return "一帧 \(byteCount) 字节，超过单帧大小上限（3×\(repliedWidth)×\(repliedHeight)/2 = \(limit) 字节）"
    }

    /// 车机的解码器认得的档次（`profile_idc`）：基线、主、高，以及高 10、高 4:2:2、高 4:4:4。
    public static let acceptedProfiles: Set<Int> = [66, 77, 100, 110, 122, 144]

    /// 车机肯不肯把这一帧当作一条画面连接上的第一帧。肯返回 nil；不肯返回原因——真车此时丢掉这一帧、
    /// 并且继续把下一帧当「第一帧」来检查，所以只要不合规矩的帧不停，屏幕就一直是黑的。
    ///
    /// 车机的做法是固定跳过前 5 个字节、把后面当序列参数集来读（不看前 5 个字节是什么），所以第一帧必须：
    /// 1. 以 4 字节起始码开头（不能是 3 字节的）；
    /// 2. 紧跟着就是序列参数集——前面不能有定界符、增强信息或别的单元；
    /// 3. 档次是车机认得的那几种（别的档次它按基线的布局去读，读出来的尺寸是错的）；
    /// 4. 参数集里的宏块数 × 16 等于手机在视频配置的应答里报的宽高（车机不管裁剪）。
    public static func firstFrameProblem(
        _ frame: Data, repliedWidth: Int, repliedHeight: Int
    ) -> String? {
        let head = [UInt8](frame.prefix(6))
        guard head.count == 6 else { return "第一帧只有 \(frame.count) 字节" }
        guard head[0] == 0, head[1] == 0, head[2] == 0, head[3] == 1 else {
            let shown = head.prefix(5).map { String(format: "%02x", $0) }.joined(separator: " ")
            return "第一帧不是以 4 字节起始码开头（开头是 \(shown)）：车机固定跳过前 5 个字节去读参数集"
        }
        let unitType = Int(head[4] & 0x1F)
        guard unitType == 7 else {
            return "第一帧起始码后面不是序列参数集（单元类型 \(unitType)）：参数集前面不能有定界符、增强信息或别的单元"
        }
        let profile = Int(head[5])
        guard acceptedProfiles.contains(profile) else {
            return "第一帧的档次是 \(profile)，车机只认 66 / 77 / 100 / 110 / 122 / 144"
        }
        guard let coded = EasyConnFirstFrameCheck.codedSize(firstFrame: frame) else {
            return "第一帧的参数集读不出尺寸"
        }
        guard coded.width == repliedWidth, coded.height == repliedHeight else {
            return
                "第一帧参数集里的尺寸是 \(coded.width)×\(coded.height)（宏块数 × 16），和应答的 \(repliedWidth)×\(repliedHeight) 对不上"
        }
        return nil
    }

    /// 车机在「等关键帧」的状态下（暂停后恢复）肯不肯放行这一帧：帧里有序列参数集、图像参数集或
    /// 即时刷新图像任一种就放行。
    public static func isRecoveryPoint(_ frame: Data) -> Bool {
        let bytes = [UInt8](frame)
        var index = 0
        while index + 3 < bytes.count {
            guard bytes[index] == 0, bytes[index + 1] == 0 else {
                index += 1
                continue
            }
            var header: Int?
            if bytes[index + 2] == 1 {
                header = index + 3
            } else if bytes[index + 2] == 0, index + 4 < bytes.count, bytes[index + 3] == 1 {
                header = index + 4
            }
            guard let header else {
                index += 1
                continue
            }
            let type = bytes[header] & 0x1F
            if type == 5 || type == 7 || type == 8 { return true }
            index = header
        }
        return false
    }

    static func hex(_ command: UInt32) -> String { "0x" + String(command, radix: 16, uppercase: true) }
}

/// 一条不合规矩的事：一句人看得懂的话。
public struct RuleViolation: Error, Equatable, Sendable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}
