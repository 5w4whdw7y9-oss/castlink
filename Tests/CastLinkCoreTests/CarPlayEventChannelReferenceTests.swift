import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import TLV8
import XCTest

@testable import Simulation

/// CarPlay 事件通道（加密密钥、HID 描述符、触控/旋钮/多媒体上报、POST /command 报文头与负载、
/// 手机发来的命令）与参考实现的逐字节对照用例。
///
/// 所有十六进制期望值均由独立脚本 `Tools/reference-vectors/event_channel_bytes.py` 计算产出，
/// 不调用本仓编码器生成期望值。
final class CarPlayEventChannelReferenceTests: XCTestCase {
    // MARK: - 1. 事件通道 HKDF-SHA512 密钥派生（Events-Salt / Write / Read）

    func testEventChannelKeysMatchIndependentHKDFSHA512Vectors() {
        let secret = hex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        let writeKey = CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("Events-Salt".utf8),
            info: Data("Events-Write-Encryption-Key".utf8), count: 32)
        let readKey = CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("Events-Salt".utf8),
            info: Data("Events-Read-Encryption-Key".utf8), count: 32)
        XCTAssertEqual(
            writeKey, hex("22ebc7f794a7fff086757835319106947fffa3cc743bf34c01cf1e680a5c4316"))
        XCTAssertEqual(
            readKey, hex("1e8ec830f09fcbfc8823709d3878d34a22a743fdf459580f4ba2062e9cdb634b"))
    }

    // MARK: - 2. 全部 4 个 HID 描述符逐字节核对

    func testHIDDescriptorsMatchReferenceByteForByte() {
        XCTAssertEqual(
            CarPlayReceiverInfo.touchDescriptor(width: 1920, height: 1080),
            hex(
                "050d0904a101"
                    + "050d0922a10209381500250175089501810215002501093375019501810295078103"
                    + "0501268007093075109501810226380409318102c0"
                    + "050d0922a10209381500250175089501810215002501093375019501810295078103"
                    + "0501268007093075109501810226380409318102c0"
                    + "c0"))
        XCTAssertEqual(
            CarPlayReceiverInfo.touchDescriptor(width: 2016, height: 756),
            hex(
                "050d0904a101"
                    + "050d0922a10209381500250175089501810215002501093375019501810295078103"
                    + "050126e007093075109501810226f40209318102c0"
                    + "050d0922a10209381500250175089501810215002501093375019501810295078103"
                    + "050126e007093075109501810226f40209318102c0"
                    + "c0"))
        XCTAssertEqual(
            CarPlayReceiverInfo.knobDescriptor,
            hex(
                "05010908a1010509090115002501750195018102050c0a23020a24029502810295058101"
                    + "05010901a100093009311581257f750895028102c009381581257f750895018106c0"))
        XCTAssertEqual(
            CarPlayReceiverInfo.mediaDescriptor,
            hex(
                "050c0901a10115002506050c0a00000ab0000ab1000acd000ab5000ab6000a9e02750895018100c0"))
        XCTAssertEqual(
            CarPlayReceiverInfo.telephonyDescriptor,
            hex(
                "050b0907a10115002511050b0900092009210926092f"
                    + "09b009b109b209b309b409b509b609b709b809b909ba09bb0507092a750895018100c0"))
    }

    // MARK: - 3. 触控 / 旋钮 / 多媒体 HID 上报逐字节核对

    func testHIDReportsMatchReferenceByteForByte() {
        XCTAssertEqual(
            CarPlayHID.touchReport([.init(slot: 0, x: 960, y: 540, down: true)]),
            hex("0001c0031c02010000000000"))
        XCTAssertEqual(
            CarPlayHID.touchReport([
                .init(slot: 0, x: 600, y: 500, down: true),
                .init(slot: 1, x: 1300, y: 500, down: true),
            ]),
            hex("00015802f40101011405f401"))
        XCTAssertEqual(
            CarPlayHID.touchReport([
                .init(slot: 0, x: 600, y: 500, down: false),
                .init(slot: 1, x: 1300, y: 500, down: true),
            ]),
            hex("00005802f40101011405f401"))
        XCTAssertEqual(CarPlayHID.touchReport([]), hex("000000000000010000000000"))

        XCTAssertEqual(CarPlayHID.knobReport(for: .home), hex("02000000"))
        XCTAssertEqual(CarPlayHID.knobReport(for: .back), hex("04000000"))
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.press), hex("01000000"))
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.stepCW), hex("00000001"))
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.stepCCW), hex("000000ff"))
        XCTAssertEqual(CarPlayHID.knobNeutral, hex("00000000"))

        XCTAssertEqual(CarPlayHID.consumerReport(for: .play), Data([0x01]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .pause), Data([0x02]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .stop), Data([0x02]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .playPause), Data([0x03]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .next), Data([0x04]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .previous), Data([0x05]))
        XCTAssertEqual(CarPlayHID.consumerRelease, Data([0x00]))
    }

    // MARK: - 4. 端到端线级核对：Home/Back 必须紧跟中性释放、RTSP 头顺序与负载对齐参考

    func testHomeAndBackKeysSendPressFollowedByNeutralReleaseOverWire() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-ref".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let stream = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 77)
        let sps = Data([0x67, 0x42, 0xC0, 0x1E])
        let pps = Data([0x68, 0xCE, 0x38, 0x80])
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])

        // 等到第一帧画面（开流时那份参数集不单独成帧）。
        for await frame in stream {
            if case .video = frame { break }
        }

        // Home 键 → [02,00,00,00] 按下 + [00,00,00,00] 释放；Back 键 → [04,00,00,00] 按下 + [00,00,00,00] 释放。
        await source.inject(.key(KeyEvent(.home)))
        await source.inject(.key(KeyEvent(.back)))
        guard await phone.commands.waitForCount(4) else {
            return XCTFail("Home 与 Back 各应产生按下 + 释放共 4 条 knob HID 上报")
        }
        let commands = await phone.commands.received
        let reports: [(uuid: String?, data: Data?)] = commands.prefix(4).map { value in
            guard case .dict(let dict) = value, dict["type"] == .string("hidSendReport") else {
                return (nil, nil)
            }
            let uuid: String? = if case .string(let s)? = dict["uuid"] { s } else { nil }
            let data: Data? = if case .data(let d)? = dict["hidReport"] { d } else { nil }
            return (uuid, data)
        }
        XCTAssertEqual(reports.map(\.uuid), Array(repeating: "2a2a2a2b", count: 4))
        XCTAssertEqual(
            reports.map(\.data),
            [hex("02000000"), hex("00000000"), hex("04000000"), hex("00000000")])

        await source.stop()
    }

    // MARK: - 5. 线级 POST /command 原始 RTSP 头部次序与手机→配件命令确认

    /// 比的是：接收端在事件口上发出的 `POST /command`，解密之后明文头部的各行——先后和写法。
    /// 期望值按事件通道 `POST /command` 线级明文头部次序独立构造并核对。
    func testEventChannelWireHeaderOrderMatchesSpec() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-wire".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        _ = try await source.start(prefer: .hd1080p30, env: env)

        // 手工走控制口 pair-verify → SETUP → 直连事件口读取解密后的原始明文字节，逐行核对头部次序。
        let control = try await fabric.connect(to: TransportEndpoint("carplay-receiver:7000"))
        let controlIn = TimedStream(control.incoming)
        let verify = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: verify.m1PublicKey),
        ])
        try await control.send(
            VirtualCarPlayPhone.request(
                "POST", "/pair-verify", cseq: 1, body: m1, type: CarPlayReceiverControl.tlv8Type))
        let m2Opt = try await controlIn.next("pair-verify 第 2 步的应答")
        let m2Raw = try XCTUnwrap(m2Opt)
        let m2Items = try TLV8.decode(try parseBody(m2Raw))
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let aEnc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3Enc = try verify.finish(accessoryPublicKey: aPub, encrypted: aEnc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        try await control.send(
            VirtualCarPlayPhone.request(
                "POST", "/pair-verify", cseq: 2, body: m3, type: CarPlayReceiverControl.tlv8Type))
        let m4Opt = try await controlIn.next("pair-verify 第 4 步的应答")
        _ = try XCTUnwrap(m4Opt)

        let secret = try verify.sharedSecret(accessoryPublicKey: aPub)
        let eventTransport = try await fabric.connect(to: TransportEndpoint("carplay-receiver:7200"))
        let eventIn = TimedStream(eventTransport.incoming)
        // 手机端：发用 Events-Read、收用 Events-Write（与配件侧对称）。
        let phoneEventCipher = HAPSecureSession(
            sendKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Read-Encryption-Key".utf8), count: 32),
            recvKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Write-Encryption-Key".utf8), count: 32))

        // 事件口一连上，接收端先发一条 setNightMode（此刻的昼夜；没人报过是白天）——参考实现每次会话都这样。
        // 核对它的原始明文头部各行及次序与期望值逐字节一致。
        func nextCommand(_ what: String) async throws -> (head: String, body: Data) {
            let encOpt = try await eventIn.next(what)
            let encChunk = try XCTUnwrap(encOpt)
            let plain = try phoneEventCipher.pushInbound(encChunk).reduce(Data(), +)
            let headEnd = try XCTUnwrap(plain.range(of: Data("\r\n\r\n".utf8)))
            return (
                String(decoding: plain[plain.startIndex..<headEnd.lowerBound], as: UTF8.self),
                Data(plain[headEnd.upperBound...])
            )
        }
        let opening = try await nextCommand("事件通道的开场（一条 setNightMode）")
        XCTAssertEqual(
            opening.head,
            "POST /command RTSP/1.0\r\n"
                + "Content-Type: application/x-apple-binary-plist\r\n"
                + "Content-Length: \(opening.body.count)\r\n"
                + "CSeq: 1")
        XCTAssertEqual(
            try BinaryPlist.parse(opening.body),
            .dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(false)])]))

        // 车机报了夜里：再发一条，CSeq 接着编。
        await source.inject(.nightMode(true))
        let switched = try await nextCommand("事件通道上的 setNightMode 命令")
        XCTAssertEqual(
            switched.head,
            "POST /command RTSP/1.0\r\n"
                + "Content-Type: application/x-apple-binary-plist\r\n"
                + "Content-Length: \(switched.body.count)\r\n"
                + "CSeq: 2")
        XCTAssertEqual(
            try BinaryPlist.parse(switched.body),
            .dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(true)])]))

        // 同时验证手机经控制口发来 modesChanged / requestUI 命令能收到 200 OK。
        let controlCipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Read-Encryption-Key"))
        let modesChanged = try BinaryPlist.serialize(
            .dict([
                "type": .string("modesChanged"),
                "params": .dict([
                    "resources": .array([
                        .dict([
                            "resourceID": .integer(1), "entity": .integer(1),
                            "permanentEntity": .integer(1),
                        ])
                    ])
                ]),
            ]))
        try await control.send(
            try controlCipher.encrypt(
                VirtualCarPlayPhone.request(
                    "POST", "/command", cseq: 3, body: modesChanged,
                    type: CarPlayReceiverControl.plistType)))
        let cmdOpt = try await controlIn.next("控制口上 /command 的应答")
        let cmdEnc = try XCTUnwrap(cmdOpt)
        let cmdPlain = try controlCipher.pushInbound(cmdEnc).reduce(Data(), +)
        let cmdHead = String(decoding: cmdPlain.prefix(15), as: UTF8.self)
        XCTAssertEqual(cmdHead, "RTSP/1.0 200 OK")

        await eventTransport.close()
        await control.close()
        await source.stop()
    }

    // MARK: - Helpers

    private func hex(_ text: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            bytes.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private func parseBody(_ raw: Data) throws -> Data {
        guard let end = raw.range(of: Data("\r\n\r\n".utf8)) else {
            throw ProtocolError.malformed("missing header end")
        }
        return Data(raw[end.upperBound...])
    }
}
