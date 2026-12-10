import Foundation

/// 用例里的假车机：模拟蓝牙建网几条报文的应答格式。
///
/// 只有字节进出，没有蓝牙：手机往「写」的那条特征上写来一块就调 `written`，返回的是车机随后从「通知」那条
/// 特征上推回来的各块。帧的拼法、读法在这里另写了一遍，不用产品那一套——两头用同一段代码的话，两头一起错
/// 的地方用例看不出来。读手机写来的块采用简单的块首重置做法：一块以 `$` 开头就把攒着的扔掉。
///
/// **这里模拟的多数分支尚未在实车上逐一验过**：实车上已走通 `b364` 单特征变换模式下的身份帧
/// （`0x30` → 车机回 `0x59` 并推 `ftBindSuccess`）与请建网（`0x50` 返回热点凭据），其余分支
/// （明文摆法 `b362`/`b363`、`status=-1` 重试、车机用手机热点 `0x52`/`0x53` 等）尚未在实车上验证。
public final class VirtualEasyConnBluetoothCar: @unchecked Sendable {
    /// 车机的热点。
    public struct Network: Sendable {
        public var ssid = "CarAP-1234"
        public var password = "car-secret-1"
        public var auth = "WPA2"
        public var mac = "02:00:00:00:12:34"
        public var name = "DemoHU"
        public var mode = 1

        public init() {}
    }

    public struct Behavior: Sendable {
        /// `0x30` 的回答里的能力位（`0x01` 导航小图标、`0x02` 建网）；nil 就不带这一项。
        public var supportFunction: Int? = 3
        /// 接连几次建网请求各回什么状态；用完了重复最后一个；空的就不回。
        public var statuses: [Int] = [1]
        /// 回「要手机连它」（状态 1）时带的热点；nil 不带。
        public var network: Network? = Network()
        /// 推回来的每一块最多多少字节。
        public var notifyChunk = 20
        /// 数字都写成字符串（`"status":"1"`）。
        public var numbersAsStrings = false
        /// 热点那一段写成一个字符串（里面是 JSON），不是嵌套的对象。
        public var networkAsString = false
        /// 回答里多带几项文档里没有的字段。
        public var extraFields = false
        /// 收到手机的热点（`0x52`）之后推来的自己的地址；nil 不推。
        public var addressAfterPhoneAccessPoint: String? = "192.168.43.1"
        /// 回答的校验故意写错。
        public var corruptsChecksum = false
        /// 拿哪个命令号回手机的 `0x30`。平常就是 `0x30`；有的实车回的是 `0x59`——一条我们
        /// 不认得的命令。
        public var answersHelloAs: UInt8 = 0x30
        /// 回手机的 `0x30` 时报的车机编号（`uuid`）。要摆「蓝牙连上的和局域网上的是同一台车」，照成套的那一份
        /// 给（`VirtualCarIdentity.serial`）。
        public var serial = "HU-0001-TEST"

        public init() {}
    }

    private let lock = NSLock()
    private let behavior: Behavior
    private var buffer: [UInt8] = []
    private var frames: [(command: UInt8, payload: Data)] = []
    private var dropped = 0
    private var buildNetRequests = 0

    public init(_ behavior: Behavior = Behavior()) {
        self.behavior = behavior
    }

    /// 车机收齐的每一帧。
    public var received: [(command: UInt8, payload: Data)] { lock.withLock { frames } }
    /// 车机丢掉了几段不成帧的字节。
    public var discarded: Int { lock.withLock { dropped } }

    /// 手机写来一块；返回车机随后推回来的各块（没有回答时是空的）。
    public func written(_ chunk: Data) -> [Data] {
        lock.withLock {
            if chunk.first == 0x24 { buffer.removeAll() }
            buffer.append(contentsOf: chunk)
            guard buffer.count >= 3 else { return [] }
            let total = Int(buffer[2]) + 1
            guard buffer.count >= total else { return [] }
            let frame = Array(buffer[0..<total])
            buffer.removeAll()
            guard total >= 5, frame[0] == 0x24, frame[total - 1] == 0x0A,
                frame[0..<(total - 2)].reduce(0, ^) == frame[total - 2]
            else {
                dropped += 1
                return []
            }
            frames.append((frame[1], Data(frame[3..<(total - 2)])))
            return answer(to: frame[1])
        }
    }

    /// 车机自己推一帧（内容是一个 JSON 对象）。
    public func push(command: UInt8, _ object: [String: Any]) -> [Data] {
        lock.withLock { notify(command, object) }
    }

    /// 车机自己推一段原样的字节（不成帧的也行），按通知的块大小切。
    public func pushRaw(_ bytes: Data) -> [Data] {
        lock.withLock { split(bytes) }
    }

    private func answer(to command: UInt8) -> [Data] {
        switch command {
        case 0x30:
            var object: [String: Any] = ["uuid": behavior.serial, "pwd": "1234", "blesdk": number(2)]
            if let supportFunction = behavior.supportFunction {
                object["supportFunction"] = number(supportFunction)
            }
            return notify(behavior.answersHelloAs, object)
        case 0x50:
            guard !behavior.statuses.isEmpty else { return [] }
            let status = behavior.statuses[min(buildNetRequests, behavior.statuses.count - 1)]
            buildNetRequests += 1
            var object: [String: Any] = ["status": number(status)]
            if status == 2 { object["phoneApFrequency"] = number(5745) }
            if status == 1, let network = behavior.network {
                let info: [String: Any] = [
                    "ssid": network.ssid, "pwd": network.password, "auth": network.auth, "mac": network.mac,
                    "name": network.name, "mode": number(network.mode),
                ]
                if behavior.networkAsString, let data = try? JSONSerialization.data(withJSONObject: info) {
                    object["carNetDeviceInfo"] = String(decoding: data, as: UTF8.self)
                } else {
                    object["carNetDeviceInfo"] = info
                }
            }
            return notify(0x50, object)
        case 0x52:
            guard let address = behavior.addressAfterPhoneAccessPoint else { return [] }
            return notify(
                0x53,
                ["cnt": number(1), "data": [["name": "wlan0", "ip": address, "mask": "255.255.255.0"]]])
        default:
            return []
        }
    }

    private func number(_ value: Int) -> Any { behavior.numbersAsStrings ? "\(value)" as Any : value as Any }

    private func notify(_ command: UInt8, _ object: [String: Any]) -> [Data] {
        var object = object
        if behavior.extraFields {
            object["futureField"] = ["nested": true, "list": [1, 2, 3]] as [String: Any]
            object["anotherOne"] = "x"
        }
        guard let body = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            body.count <= 251
        else { return [] }
        var frame: [UInt8] = [0x24, command, UInt8(body.count + 4)]
        frame.append(contentsOf: body)
        var check = frame.reduce(0, ^)
        if behavior.corruptsChecksum { check ^= 0x5A }
        frame.append(check)
        frame.append(0x0A)
        return split(Data(frame))
    }

    private func split(_ bytes: Data) -> [Data] {
        let size = max(1, behavior.notifyChunk)
        let all = [UInt8](bytes)
        return stride(from: 0, to: all.count, by: size).map { Data(all[$0..<min($0 + size, all.count)]) }
    }
}
