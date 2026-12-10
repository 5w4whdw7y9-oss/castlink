import Foundation

/// 协议内核统一错误。各协议解析器面对任意输入均不得触发断言失败或崩溃：合法或半包输入产出结果或等待后续字节，
/// 非法或超限输入抛出本错误。
public enum ProtocolError: Error, Sendable, Equatable {
    /// 报文结构非法。
    case malformed(String)
    /// 超出缓冲/长度上限（防御性，抵御恶意或损坏输入）。
    case limitExceeded(String)
    /// 协商失败（双方能力不匹配）。
    case negotiationFailed(String)
    /// 鉴权/配对失败。
    case authenticationFailed(String)
    /// 流已关闭后又被写入。
    case closed
    /// 等待对端动作超时（握手/协商阶段，防止永久挂起）。
    case timedOut(String)
}
