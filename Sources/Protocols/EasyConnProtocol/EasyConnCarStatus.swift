import Foundation

/// 车机状态通知（C2P `0x10460`，载荷是 JSON；手机回 `0x10461`）。
///
/// 真接收端上抓到过两种载荷：`{"bluetooth":4128}`，和声音焦点变化 `{"audioFocusChange":N}`。
/// 不回的话车机侧记发送状态失败且不重试。
public enum EasyConnCarStatus {
    public static let command: UInt32 = 0x0001_0460
    public static let replyCommand: UInt32 = 0x0001_0461

    /// 车机一侧声音焦点的变化：4144 / 4145 / 4147 / 4149 在真接收端报文中实际见到过；
    /// 4146 / 4148 为短暂获得焦点取值，没有在实际报文里见到过。
    public enum AudioFocusChange: Int, Sendable, Equatable, CaseIterable {
        /// 焦点到手。短暂失去或被压低之后，车机自己恢复播放。
        case gained = 4144
        /// 短暂地拿到焦点（实际报文中较少见到）。按拿到焦点处理，和 `gained` 一样。
        case gainedTransiently = 4146
        /// 拿到焦点、别人压低音量（系统的「短暂获得、可压低」）。同上，按拿到焦点处理。
        case gainedWithDucking = 4148
        /// 永久失去（车机切到收音机、本地音乐）。车机的播放器停掉；抢占方放开焦点后系统不会自动还回来，
        /// 车机一直静音，直到收到新的 AudioStart 或重连。
        case lostPermanently = 4145
        /// 短暂失去（导航播报、来电）。车机立刻静音，焦点回来时自己恢复。
        case lostTransiently = 4147
        /// 被压低音量。车机照常播放。
        case ducked = 4149
    }

    /// 从载荷里取声音焦点的变化。载荷不是 JSON 对象、没有这一项、或取值不认识，返回 nil。
    public static func audioFocusChange(in body: Data) -> AudioFocusChange? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let value = (object["audioFocusChange"] as? NSNumber)?.intValue
        else { return nil }
        return AudioFocusChange(rawValue: value)
    }

    /// 声音焦点变化的载荷（虚拟车机和用例用）。
    public static func encode(_ change: AudioFocusChange) -> Data {
        Data(#"{"audioFocusChange":\#(change.rawValue)}"#.utf8)
    }

    /// 车机的投屏应用在前台还是后台（`{"runStatus": N}`）。车机切到其他界面（收音机、原厂导航、
    /// 设置）时退到后台：先关视频口、再关控制口，业务口两条留着，约半秒后发 `background`；
    /// 回到前台先发 `foreground`，随后重新连控制口和视频口。
    public enum RunStatus: Int, Sendable, Equatable, CaseIterable {
        case foreground = 4176
        case background = 4177
    }

    /// 从载荷里取前后台状态。载荷不是 JSON 对象、没有这一项、或取值不认识，返回 nil。
    public static func runStatus(in body: Data) -> RunStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let value = (object["runStatus"] as? NSNumber)?.intValue
        else { return nil }
        return RunStatus(rawValue: value)
    }

    /// 前后台状态的载荷（虚拟车机和用例用）。
    public static func encode(_ status: RunStatus) -> Data {
        Data(#"{"runStatus":\#(status.rawValue)}"#.utf8)
    }
}
