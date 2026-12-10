import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 每台接收端的「屏幕 DPI」：存的是 DPI，每次开始投屏按当时的像素折成毫米报给手机；默认「自动」。
/// 手机拿它怎么画不归我们管：界面上不说缩不缩、不评价，只有一句说明。
public struct ScreenDPISetting: Sendable, Equatable {
    public struct Choice: Sendable, Equatable, Identifiable {
        public let id: String
        /// 选它就存这个；nil 是「自动」。
        public let dotsPerInch: Int?
        public let title: String
        /// 「自动」那一行带出的数和屏宽（这块屏算出来的），或者还算不出时的一句；别的值带屏宽，像素不知道时为 nil。
        public let detail: String?
        public let isSelected: Bool
    }

    /// 说的是哪一台：选了就存到它名下。
    public let receiver: DiscoveredPeer
    /// 那一行右边写的：「自动（135，屏宽 358 毫米）」「自动」或指定的数（带屏宽）。像素不知道时不写屏宽。
    public let value: String
    /// 存着的数在这块屏上用不了、开始投屏时按自动算了：那一行下面说一句；别的时候为 nil。
    public let note: String?
    public let choices: [Choice]
    /// 「其他」里能填的整数：像素知道时按这块屏算，不知道时先按宽松的一段收（`InterfaceSizing.dotsPerInchRangeWithoutPixels`）；
    /// 到开始投屏那一刻这块屏用不了，就按自动。
    public let accepted: ClosedRange<Int>
    /// 能填的范围是不是按这块屏算的。
    public let knowsScreen: Bool
    public let footer: String
    /// 这一行点不点得进去（`CastPresentation.keepsSettings(of:)`）：这一台名下什么都不记时置灰。
    public let isEditable: Bool
}

extension CastPresentation {
    /// 常用值：只列数、不评价。这块屏填不了的、和「自动」一样的不列。
    static let commonDotsPerInch = [135, 160, 202, 240]

    /// 详情里「车载界面」那一组的「屏幕 DPI」；内容源不是车载界面时为 nil。说的是哪一台：点进来的那一台，没有就是正在投的、
    /// 刚失败的那一台。
    public func screenDPI(about receiver: ReceiverRow?, in snapshot: CastSnapshot) -> ScreenDPISetting? {
        guard let peer = receiver?.peer ?? snapshot.session?.peer ?? snapshot.failedPeer else { return nil }
        return screenDPI(of: peer, in: snapshot)
    }

    func screenDPI(of peer: DiscoveredPeer, in snapshot: CastSnapshot) -> ScreenDPISetting? {
        guard snapshot.selectedSource?.isInCarInterface == true else { return nil }
        let saved = snapshot.interfaceSizes[ReceiverInterfaceSize.key(for: peer)]
        let pixels = saved.flatMap { saved in
            saved.pixelWidth.flatMap { width in saved.pixelHeight.map { (width: width, height: $0) } }
        }
        var own: Int?
        if case .dotsPerInch(let density)? = saved?.choice { own = Int(density.rounded()) }
        let automatic = pixels.map {
            Int(InterfaceSizing.automaticDPI(width: $0.width, height: $0.height).rounded())
        }
        let screenRange = pixels.flatMap {
            InterfaceSizing.dotsPerInchRange(width: $0.width, height: $0.height)
        }
        let accepted = screenRange ?? InterfaceSizing.dotsPerInchRangeWithoutPixels
        let rejected =
            own.flatMap { own in
                pixels.map {
                    !InterfaceSizing.accepts(dotsPerInch: Double(own), width: $0.width, height: $0.height)
                }
            } ?? false

        let widthMM = { (dotsPerInch: Int) -> Int? in
            pixels.flatMap {
                InterfaceSizing.physicalWidthMM(forDotsPerInch: Double(dotsPerInch), width: $0.width)
            }.map { Int($0) }
        }
        let withWidth = { (dotsPerInch: Int) in
            widthMM(dotsPerInch).map { self.copy.dpiWithWidth(dotsPerInch, widthMM: $0) }
                ?? String(dotsPerInch)
        }
        // 「自动」报给手机的毫米是直接定的整数、DPI 是从它倒算的：拿取整后的 DPI 再折回去有的屏会差 1，
        // 这一项写实际报出去的那个数
        let automaticWidthMM = pixels.map {
            Int(InterfaceSizing.resolve(nil, width: $0.width, height: $0.height).physicalWidthMM.rounded())
        }
        let automaticWithWidth = { (automatic: Int) in
            automaticWidthMM.map { self.copy.dpiWithWidth(automatic, widthMM: $0) } ?? String(automatic)
        }
        let auto = ScreenDPISetting.Choice(
            id: "auto", dotsPerInch: nil, title: copy.dpiAutomatic,
            detail: automatic.map(automaticWithWidth) ?? copy.dpiNotYetKnown, isSelected: own == nil)
        let values = Set(
            Self.commonDotsPerInch.filter { $0 != automatic && accepted.contains($0) }
                + (own.map { [$0] } ?? []))
        let choices =
            [auto]
            + values.sorted().map {
                ScreenDPISetting.Choice(
                    id: "dpi-\($0)", dotsPerInch: $0, title: String($0),
                    detail: widthMM($0).map(copy.dpiScreenWidth), isSelected: $0 == own)
            }
        return ScreenDPISetting(
            receiver: peer,
            value: own.map(withWidth)
                ?? automatic.map { automatic in
                    automaticWidthMM.map { copy.dpiAutomatic(automatic, widthMM: $0) }
                        ?? copy.dpiAutomatic(automatic)
                } ?? copy.dpiAutomatic,
            note: rejected ? copy.dpiRejected : nil, choices: choices, accepted: accepted,
            knowsScreen: screenRange != nil, footer: copy.dpiFooter, isEditable: Self.keepsSettings(of: peer))
    }

    /// 「其他」里填的字：能用就给出那个整数；不能用时说能填的范围。空着的两样都没有。
    public func screenDPIEntry(_ text: String, in setting: ScreenDPISetting) -> (
        dotsPerInch: Int?, problem: String?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return (nil, nil) }
        guard let number = Int(trimmed), setting.accepted.contains(number) else {
            return (
                nil,
                copy.dpiRange(
                    setting.accepted.lowerBound, setting.accepted.upperBound, thisScreen: setting.knowsScreen)
            )
        }
        return (number, nil)
    }
}
