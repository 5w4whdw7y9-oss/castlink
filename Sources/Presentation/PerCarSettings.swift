import CastLinkAppCore
import CastLinkCore

/// 详情「车载界面」那一组里按车机记的那几项（车机热点、屏幕 DPI）共用的两句判断。帧率上限不在里面：它只有设置里
/// 全局的那一条，所有车机都按它。
extension CastPresentation {
    /// 按车机记的那几项在这一台名下存不存得下。扫描找到的车机认不出是哪一台，存不下
    /// （`ReceiverInterfaceSize.isKept`）：详情里那几行置灰、点不进去——点进去改了也不会变。
    public static func keepsSettings(of peer: DiscoveredPeer) -> Bool { ReceiverInterfaceSize.isKept(peer) }

    /// 那一组页脚的头一句：这一台是扫描找到的、认不出身份，按车机存的设置对不上它（那几行为什么点不了）。别的
    /// 车机没有这一句；内容源不是车载界面时也没有。说的是哪一台同 `screenDPI(about:in:)`。
    public func perCarSettingsNote(about receiver: ReceiverRow?, in snapshot: CastSnapshot) -> String? {
        guard snapshot.selectedSource?.isInCarInterface == true,
            let peer = receiver?.peer ?? snapshot.session?.peer ?? snapshot.failedPeer,
            peer.origin == .probed
        else { return nil }
        return copy.probedCarNote
    }
}
