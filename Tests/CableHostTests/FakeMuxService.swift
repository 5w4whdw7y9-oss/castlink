import Foundation
import XCTest

@testable import CableHost

/// 假的复用服务：在一个临时的 Unix 套接字上，按真服务的线上格式应答「列设备」和「连端口」，
/// 「连端口」成功之后那条连接按配置扮演设备上的那个端口。
///
/// 它不用被测的编解码：头是手拆的，应答的属性列表是照真服务的样子写死的文本——
/// 这样被测的一头写错了格式，两头不会错到一起去。
final class FakeMuxService: @unchecked Sendable {
    /// 「连端口」成功之后，这个端口怎么表现。
    enum Port {
        /// 收到什么回什么，对面关了就关。
        case echo
        /// 应答和这段数据挤在同一次写里发出去，然后收到什么回什么。
        case greetsInTheSameWrite(Data)
        /// 连上就关。
        case hangsUp
        /// 只收不回；对面关了写方向之后，回一句「收到 N 字节」再关。
        case countsThenReplies
    }

    /// 服务本身怎么（不）守规矩。
    enum Manner {
        case proper
        /// 收了请求不回话。
        case silent
        /// 收了请求就关。
        case hangsUp
        /// 回一段头合规矩、内容不是属性列表的东西。
        case garbage
        /// 应答里的标签不是请求里的那个。
        case wrongTag
        /// 应答一个字节一个字节地发。
        case dribbles
        /// 头里写的长度大得离谱。
        case hugeLength
        /// 答非所问：问列表回「成功」，问连端口回列表。
        case swapsAnswers
    }

    struct Request: Equatable {
        var type: String
        var deviceID: Int?
        /// 请求里 PortNumber 那个数原样。
        var portField: Int?
    }

    let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var stopping = false
    private var open: Set<Int32> = []
    private var seen: [Request] = []
    private var devicesNow: [Usbmux.Device]
    private var portsNow: [UInt16: Port]
    private var mannerNow = Manner.proper
    private let serving = DispatchGroup()

    init(devices: [Usbmux.Device] = [FakeMuxService.phone], ports: [UInt16: Port] = [:]) throws {
        path = NSTemporaryDirectory() + "clmux-\(UInt32.random(in: 0...UInt32.max)).sock"
        devicesNow = devices
        portsNow = ports
        let accepting = try HostSocket.listenUnix(path: path)
        listener = accepting
        serving.enter()
        Thread.detachNewThread { [self] in
            while let connection = HostSocket.acceptOne(accepting) {
                let admitted = lock.withLock { () -> Bool in
                    guard !stopping else { return false }
                    open.insert(connection)
                    return true
                }
                guard admitted else {
                    HostSocket.closeDescriptor(connection)
                    break
                }
                serving.enter()
                Thread.detachNewThread { [self] in
                    serve(connection)
                    lock.withLock { _ = open.remove(connection) }
                    HostSocket.closeDescriptor(connection)
                    serving.leave()
                }
            }
            serving.leave()
        }
    }

    static let phone = Usbmux.Device(
        id: 7, serialNumber: "00008030-001C2D3E4F5A002E", connectionType: "USB", productID: 4776)

    var manner: Manner {
        get { lock.withLock { mannerNow } }
        set { lock.withLock { mannerNow = newValue } }
    }

    var requests: [Request] { lock.withLock { seen } }

    /// 可以重复调。
    func stop() {
        let inFlight = lock.withLock { () -> [Int32]? in
            guard !stopping else { return nil }
            stopping = true
            return Array(open)
        }
        guard let inFlight else { return }
        for connection in inFlight { HostSocket.interrupt(connection) }
        // 叫醒卡在 accept 里的线程：自己连自己一下。
        if let poke = try? HostSocket.connectUnix(path: path) { HostSocket.closeDescriptor(poke) }
        serving.wait()
        HostSocket.closeDescriptor(listener)
        unlink(path)
    }

    private func serve(_ connection: Int32) {
        guard let header = readExactly(connection, 16) else { return }
        func field(_ index: Int) -> UInt32 {
            UInt32(header[index * 4]) | UInt32(header[index * 4 + 1]) << 8 | UInt32(header[index * 4 + 2])
                << 16
                | UInt32(header[index * 4 + 3]) << 24
        }
        let length = Int(field(0))
        let tag = field(3)
        guard field(1) == 1, field(2) == 8, length >= 16, let body = readExactly(connection, length - 16),
            let fields =
                (try? PropertyListSerialization.propertyList(from: Data(body), options: [], format: nil))
                as? [String: Any]
        else {
            send(connection, tag: tag, body: Self.result(1))
            return
        }
        let request = Request(
            type: fields["MessageType"] as? String ?? "", deviceID: fields["DeviceID"] as? Int,
            portField: fields["PortNumber"] as? Int)
        let (manner, devices, ports) = lock.withLock { () -> (Manner, [Usbmux.Device], [UInt16: Port]) in
            seen.append(request)
            return (mannerNow, devicesNow, portsNow)
        }

        switch manner {
        case .proper: break
        case .silent:
            _ = try? HostSocket.read(connection)
            return
        case .hangsUp: return
        case .garbage:
            send(connection, tag: tag, body: "这不是属性列表")
            return
        case .wrongTag:
            send(connection, tag: tag &+ 1, body: Self.result(0))
            return
        case .dribbles:
            for byte in Self.frame(tag: tag, body: Self.deviceList(devices)) {
                try? HostSocket.writeAll(connection, Data([byte]))
            }
            return
        case .hugeLength:
            var frame = Self.frame(tag: tag, body: Self.result(0))
            frame.replaceSubrange(0..<4, with: [0xff, 0xff, 0xff, 0x7f])
            try? HostSocket.writeAll(connection, frame)
            _ = try? HostSocket.read(connection)
            return
        case .swapsAnswers:
            send(
                connection, tag: tag,
                body: request.type == "ListDevices" ? Self.result(0) : Self.deviceList(devices))
            return
        }

        switch request.type {
        case "ListDevices":
            send(connection, tag: tag, body: Self.deviceList(devices))
        case "Connect":
            guard let id = request.deviceID, devices.contains(where: { $0.id == id }) else {
                send(connection, tag: tag, body: Self.result(2))
                return
            }
            // 真服务拿到的是「网络字节序的 16 位数按本机整数写出来」，换回来才是端口。
            let swapped = UInt16(truncatingIfNeeded: request.portField ?? 0).byteSwapped
            guard let behaviour = ports[swapped] else {
                send(connection, tag: tag, body: Self.result(3))
                return
            }
            play(behaviour, on: connection, accepted: Self.frame(tag: tag, body: Self.result(0)))
        default:
            send(connection, tag: tag, body: Self.result(1))
        }
    }

    private func play(_ behaviour: Port, on connection: Int32, accepted: Data) {
        switch behaviour {
        case .echo:
            try? HostSocket.writeAll(connection, accepted)
            echo(connection)
        case .greetsInTheSameWrite(let greeting):
            try? HostSocket.writeAll(connection, accepted + greeting)
            echo(connection)
        case .hangsUp:
            try? HostSocket.writeAll(connection, accepted)
        case .countsThenReplies:
            try? HostSocket.writeAll(connection, accepted)
            var total = 0
            while let chunk = try? HostSocket.read(connection), !chunk.isEmpty { total += chunk.count }
            try? HostSocket.writeAll(connection, Data("收到 \(total) 字节".utf8))
        }
    }

    private func echo(_ connection: Int32) {
        while let chunk = try? HostSocket.read(connection), !chunk.isEmpty {
            guard (try? HostSocket.writeAll(connection, chunk)) != nil else { return }
        }
    }

    private func readExactly(_ connection: Int32, _ count: Int) -> [UInt8]? {
        var bytes: [UInt8] = []
        while bytes.count < count {
            guard let chunk = try? HostSocket.read(connection, upTo: count - bytes.count), !chunk.isEmpty
            else {
                return nil
            }
            bytes.append(contentsOf: chunk)
        }
        return bytes
    }

    private func send(_ connection: Int32, tag: UInt32, body: String) {
        try? HostSocket.writeAll(connection, Self.frame(tag: tag, body: body))
    }

    static func frame(tag: UInt32, body: String) -> Data {
        let payload = Array(body.utf8)
        var out = Data()
        for value in [UInt32(16 + payload.count), 1, 8, tag] {
            out.append(contentsOf: [
                UInt8(value & 0xff), UInt8(value >> 8 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 24),
            ])
        }
        out.append(contentsOf: payload)
        return out
    }

    private static let prologue = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">

        """

    static func result(_ number: Int) -> String {
        prologue + """
            <dict>
            \t<key>MessageType</key>
            \t<string>Result</string>
            \t<key>Number</key>
            \t<integer>\(number)</integer>
            </dict>
            </plist>

            """
    }

    static func deviceList(_ devices: [Usbmux.Device]) -> String {
        let entries = devices.map { device in
            """
            \t\t<dict>
            \t\t\t<key>DeviceID</key>
            \t\t\t<integer>\(device.id)</integer>
            \t\t\t<key>MessageType</key>
            \t\t\t<string>Attached</string>
            \t\t\t<key>Properties</key>
            \t\t\t<dict>
            \t\t\t\t<key>ConnectionSpeed</key>
            \t\t\t\t<integer>480000000</integer>
            \t\t\t\t<key>ConnectionType</key>
            \t\t\t\t<string>\(device.connectionType)</string>
            \t\t\t\t<key>DeviceID</key>
            \t\t\t\t<integer>\(device.id)</integer>
            \t\t\t\t<key>LocationID</key>
            \t\t\t\t<integer>336592896</integer>
            \t\t\t\t<key>ProductID</key>
            \t\t\t\t<integer>\(device.productID ?? 4776)</integer>
            \t\t\t\t<key>SerialNumber</key>
            \t\t\t\t<string>\(device.serialNumber)</string>
            \t\t\t</dict>
            \t\t</dict>

            """
        }
        return prologue + "<dict>\n\t<key>DeviceList</key>\n\t<array>\n" + entries.joined()
            + "\t</array>\n</dict>\n</plist>\n"
    }
}

/// 测试里当「连本机端口的那一方」或直接用隧道的小工具：读操作都带时限，出了毛病是用例失败而不是挂住。
enum Wire {
    static let patience = 5.0

    /// 读到对面关了为止。
    static func readToEnd(_ descriptor: Int32, file: StaticString = #filePath, line: UInt = #line) -> Data {
        HostSocket.setReceiveTimeout(descriptor, seconds: patience)
        var all = Data()
        while true {
            do {
                let chunk = try HostSocket.read(descriptor)
                if chunk.isEmpty { return all }
                all.append(chunk)
            } catch {
                XCTFail("等对面关连接：\(error)（已收到 \(all.count) 字节）", file: file, line: line)
                return all
            }
        }
    }

    /// 读满这么多字节。
    static func read(_ descriptor: Int32, count: Int, file: StaticString = #filePath, line: UInt = #line)
        -> Data
    {
        HostSocket.setReceiveTimeout(descriptor, seconds: patience)
        var all = Data()
        while all.count < count {
            do {
                let chunk = try HostSocket.read(descriptor, upTo: count - all.count)
                if chunk.isEmpty { break }
                all.append(chunk)
            } catch {
                XCTFail("读 \(count) 字节：\(error)（已收到 \(all.count) 字节）", file: file, line: line)
                break
            }
        }
        return all
    }

    static func pattern(_ count: Int, seed: UInt8) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }
}

/// 收转发器报的事件，并能等到凑够几条。
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PortForwarder.Event] = []

    func record(_ event: PortForwarder.Event) { lock.withLock { events.append(event) } }

    var all: [PortForwarder.Event] { lock.withLock { events } }

    func wait(for count: Int, file: StaticString = #filePath, line: UInt = #line) -> [PortForwarder.Event] {
        let deadline = Date().addingTimeInterval(Wire.patience)
        while Date() < deadline {
            let now = all
            if now.count >= count { return now }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTFail("等 \(count) 条事件，到点只有 \(all)", file: file, line: line)
        return all
    }
}
