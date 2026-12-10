import Foundation

/// 握手里手机向车机报的自己的情况：业务口第一条上车机发 `0x10010`，手机用 `0x10011` 带这段 JSON 应答。
///
/// 只发送车机实际解析的那一组键：用于日志与状态展示，不改变投屏主链路
/// （例外是 `token` 和 `mirrorRequestReconnect`，见 `handshakeBody`）。
/// 注意包名的键为 `package`（而非 `packageName`）。
public struct EasyConnPhoneInfo: Sendable, Equatable {
    /// `phoneUUID`：安装时随机生成的一个标识，由组合根给；不是硬件编号。车机只把它显示在授权登记页上。
    /// 不给（或给空串）就不报。
    public var identifier: String?
    /// `phoneBrand`。
    public var brand: String
    /// `phoneModel`。
    public var model: String
    /// `phoneOs`。
    public var system: String
    /// `phoneOsVersion`。不给就不报。
    public var systemVersion: String?
    /// `package`：本应用自己的包名，不冒用别的应用的。不给就不报。
    public var package: String?
    /// `versionCode`：本应用的构建号，整数。这一项不报的话，车机日志里记下的是一个没初始化的数
    /// （测试台实测），所以总是报。
    public var versionCode: Int

    public init(
        identifier: String? = nil, brand: String = "Apple", model: String = "iPhone", system: String = "iOS",
        systemVersion: String? = nil, package: String? = nil, versionCode: Int = 0
    ) {
        self.identifier = identifier
        self.brand = brand
        self.model = model
        self.system = system
        self.systemVersion = systemVersion
        self.package = package
        self.versionCode = versionCode
    }

    /// `0x10011` 的报文体。键按字典序排，同样的内容每次都是同样的字节。
    ///
    /// 除了上面那些，还有几个固定的：
    /// - `token` 恒为 0：非 0 token 会与视频帧头冲突导致首帧无法解码、黑屏；明着写 0，不依赖对端默认值。
    /// - `supportFunction` 0、`supportH264IFrame` true、`supportSyncCorrectTime` false、`pxcVersion`：
    ///   我们见过的一版车机用不上这几项（没有逐项试过），照参考实现的取值填，给别的版本的车机留余地。
    ///
    /// - Parameter requestsMirrorRebuild: 要不要声明 `mirrorRequestReconnect`——画面的口断了车机只重建
    ///   画面、不拆整条会话（见 `EasyConnLiveness.mirrorRebuildLimit`）。不认这个键的车机不受影响。
    public func handshakeBody(requestsMirrorRebuild: Bool) -> Data {
        var object: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneBrand": brand, "phoneModel": model, "phoneOs": system,
            "versionCode": versionCode,
            "supportH264IFrame": true, "supportFunction": 0, "supportSyncCorrectTime": false,
            "token": 0,
        ]
        if let identifier, !identifier.isEmpty { object["phoneUUID"] = identifier }
        if let systemVersion, !systemVersion.isEmpty { object["phoneOsVersion"] = systemVersion }
        if let package, !package.isEmpty { object["package"] = package }
        if requestsMirrorRebuild { object["mirrorRequestReconnect"] = true }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}
