import Foundation

/// 媒体相关的协议常量。
public enum EasyConnMedia {
    /// 仿真占位的「视频」业务命令号。
    /// 真实 Wi-Fi 投屏视频走独立视频通道（10710）；仿真里用一个业务命令承载 Annex-B，便于端到端验证管道与编排。
    public static let videoCommand: UInt32 = 0x0100
}
