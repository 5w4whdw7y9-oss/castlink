import Foundation

// castlink-cable-host：开发机这一头经数据线连 iPhone 上的端口，验证「数据线」这条实验性的路。

/// 直接写标准输出，不经缓冲：输出被接到文件或管道里时，每一行也要当时就看得到。
@Sendable func say(_ message: String) {
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let invocation: CableHostInvocation
do {
    invocation = try CableHostInvocation.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail("\(error)\n\n\(CableHostInvocation.usage)", code: 2)
}

let client = UsbmuxClient(socketPath: invocation.socketPath)
let devices: [Usbmux.Device]
do {
    devices = try client.listDevices()
} catch {
    fail("\(error)", code: 3)
}

if invocation.command == .list {
    if devices.isEmpty { say("复用服务在，没有看到设备。") }
    for device in devices { say(CableHostReport.deviceLine(device)) }
    exit(0)
}

let device: Usbmux.Device
do {
    device = try invocation.device.pick(from: devices)
} catch {
    fail("\(error)", code: 4)
}
say("设备：\(CableHostReport.deviceLine(device))")

switch invocation.command {
case .list:
    break
case .probe(let ports):
    var reached = 0
    for port in ports {
        do {
            let tunnel = try client.openTunnel(deviceID: device.id, port: port)
            HostSocket.closeDescriptor(tunnel.descriptor)
            reached += 1
            say(CableHostReport.probeLine(port: port, failure: nil))
        } catch let failure as UsbmuxClient.Failure {
            say(CableHostReport.probeLine(port: port, failure: failure))
        } catch {
            say("\(port)：没连成——\(error)")
        }
    }
    exit(reached == ports.count ? 0 : 1)
case .forward(let mappings):
    if invocation.bindHost != "127.0.0.1" {
        say("注意：本机端口开在 \(invocation.bindHost) 上，能连到这台机器的都能经它连到手机；这条协议没有鉴权。")
    }
    var forwarders: [PortForwarder] = []
    for mapping in mappings {
        let forwarder = PortForwarder(client: client, deviceID: device.id, devicePort: mapping.devicePort) {
            event in
            say(CableHostReport.line(event, mapping: mapping))
        }
        do {
            try forwarder.start(bindHost: invocation.bindHost, localPort: mapping.localPort)
        } catch {
            fail("本机端口 \(mapping.localPort) 开不了：\(error)", code: 5)
        }
        forwarders.append(forwarder)
        say("\(invocation.bindHost):\(mapping.localPort) → 设备 \(mapping.devicePort)，等连接。Ctrl-C 结束。")
    }
    while true { sleep(3600) }
}
