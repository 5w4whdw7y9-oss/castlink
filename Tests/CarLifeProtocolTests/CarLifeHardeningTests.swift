import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// 确定的「随机」字节：1、2、3……（不含 0）。
private func fixedRandom(_ count: Int) -> Data { Data((0..<count).map { UInt8(($0 % 254) + 1) }) }

/// CarLife 纯逻辑层的边界：分帧的长度界限、proto 的畸形输入、AES 的标准向量、会话状态机的防御。
final class CarLifeHardeningTests: XCTestCase {
    private func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    // MARK: 分帧

    func testShortHeaderCarriesAtMost65535Bytes() throws {
        let largest = CarLifeMessage(channel: 1, id: 65538, payload: Data(repeating: 0xAB, count: 65_535))
        var wire = try CarLifeFraming.encode(largest)
        XCTAssertEqual(wire.prefix(2), Data([0xFF, 0xFF]))
        XCTAssertEqual(try CarLifeFraming.take(from: &wire, channel: 1), largest)
        XCTAssertTrue(wire.isEmpty)
        for channel in [1, 6] {
            XCTAssertThrowsError(
                try CarLifeFraming.encode(
                    CarLifeMessage(channel: channel, id: 1, payload: Data(count: 65_536))),
                "通道 \(channel) 用 16 位长度，65536 装不下")
        }
        // 长头通道没有这个限制。
        XCTAssertNoThrow(
            try CarLifeFraming.encode(CarLifeMessage(channel: 2, id: 1, payload: Data(count: 65_536))))
    }

    func testHeaderSizeByChannel() {
        XCTAssertEqual([1, 6].map(CarLifeFraming.headerSize), [8, 8])
        XCTAssertEqual([2, 3, 4, 5, 7].map(CarLifeFraming.headerSize), [12, 12, 12, 12, 12])
    }

    /// 入站上限是 4 MiB：正好 4 MiB 的等它收齐，多 1 字节的当场拒绝（不等、不攒）。
    func testInboundLimitIsExactlyFourMebibytes() throws {
        let limit = CarLifeFraming.maximumInboundBytes
        XCTAssertEqual(limit, 4 * 1024 * 1024)
        func header(_ length: Int) -> Data {
            Data([
                UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF),
                UInt8(length & 0xFF),
                0, 0, 0, 0, 0, 2, 0, 1,
            ])
        }
        var atLimit = header(limit)
        XCTAssertNil(try CarLifeFraming.take(from: &atLimit, channel: 2), "声明 4 MiB：合法，等数据")
        XCTAssertEqual(atLimit.count, 12, "没收齐时缓冲不动")
        var overLimit = header(limit + 1)
        XCTAssertThrowsError(try CarLifeFraming.take(from: &overLimit, channel: 2)) {
            guard case ProtocolError.limitExceeded = $0 else { return XCTFail("应是超限：\($0)") }
        }
        var absurd = header(0x7FFF_FFFF)
        XCTAssertThrowsError(try CarLifeFraming.take(from: &absurd, channel: 2))
    }

    func testFullSizeInboundMessageIsDelivered() throws {
        // 内容是下标乘 131 取低 8 位，每 256 字节一轮回：整块翻倍着铺，不逐字节造（不优化的构建里逐字节造 4 MiB 要好几秒）。
        let size = CarLifeFraming.maximumInboundBytes
        var payload = Data((0..<256).map { UInt8(truncatingIfNeeded: $0 &* 131) })
        while payload.count < size { payload.append(payload) }
        payload = payload.prefix(size)
        XCTAssertEqual(payload.count, size)
        for index in [0, 255, 256, 70_001, size - 1] {
            XCTAssertEqual(payload[index], UInt8(truncatingIfNeeded: index &* 131), "第 \(index) 字节")
        }
        var wire = try CarLifeFraming.encode(CarLifeMessage(channel: 2, id: 131_073, payload: payload))
        let message = try XCTUnwrap(try CarLifeFraming.take(from: &wire, channel: 2))
        XCTAssertEqual(message.payload, payload)
        XCTAssertTrue(wire.isEmpty)
    }

    /// 头里的保留字节车机可能不填 0：不看它们。
    func testReservedHeaderBytesAreIgnored() throws {
        var short = Data([0x00, 0x02, 0xDE, 0xAD, 0x00, 0x01, 0x80, 0x01, 0x11, 0x22])
        XCTAssertEqual(
            try CarLifeFraming.take(from: &short, channel: 1),
            CarLifeMessage(channel: 1, id: 98305, payload: Data([0x11, 0x22])))
        var long = Data([0x00, 0x00, 0x00, 0x01, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x02, 0x00, 0x01, 0x33])
        XCTAssertEqual(
            try CarLifeFraming.take(from: &long, channel: 2),
            CarLifeMessage(channel: 2, id: 131_073, payload: Data([0x33])))
    }

    /// 缓冲是从更大的数据里切出来的（下标不从 0 起）时照样解得对，取走之后剩下的也对。
    func testBufferThatIsASliceWithNonZeroStartIndex() throws {
        let first = CarLifeMessage(channel: 6, id: 425_998, payload: Data([1, 2, 3]))
        let second = CarLifeMessage(channel: 6, id: 425_992, payload: Data([4]))
        let wire = try CarLifeFraming.encode(first) + CarLifeFraming.encode(second)
        let padded = Data([0xEE, 0xEE, 0xEE, 0xEE, 0xEE]) + wire + Data([0x77])
        var slice = padded[5..<(5 + wire.count)]
        XCTAssertEqual(slice.startIndex, 5)
        XCTAssertEqual(try CarLifeFraming.take(from: &slice, channel: 6), first)
        XCTAssertEqual(try CarLifeFraming.take(from: &slice, channel: 6), second)
        XCTAssertTrue(slice.isEmpty)
        XCTAssertNil(try CarLifeFraming.take(from: &slice, channel: 6))
    }

    func testMessageIDsUseAllThirtyTwoBits() throws {
        let message = CarLifeMessage(channel: 2, id: 0xFFFF_FFFE, payload: Data([9]))
        var wire = try CarLifeFraming.encode(message)
        XCTAssertEqual(wire.subdata(in: 8..<12), Data([0xFF, 0xFF, 0xFF, 0xFE]))
        XCTAssertEqual(try CarLifeFraming.take(from: &wire, channel: 2), message)
    }

    func testEveryByteBoundaryOfAStreamIsHandled() throws {
        let messages = [
            CarLifeMessage(channel: 2, id: 131_073, payload: Data(repeating: 1, count: 300)),
            CarLifeMessage(channel: 2, id: 131_074),
            CarLifeMessage(channel: 2, id: 98_311, payload: Data([5, 6, 7])),
        ]
        let wire = try messages.reduce(Data()) { try $0 + CarLifeFraming.encode($1) }
        // 把同一条字节流在每个位置切成两段喂进去：结果都一样。
        for cut in 0...wire.count {
            var buffer = Data()
            var decoded: [CarLifeMessage] = []
            for chunk in [wire.prefix(cut), wire.suffix(wire.count - cut)] {
                buffer.append(chunk)
                while let message = try CarLifeFraming.take(from: &buffer, channel: 2) {
                    decoded.append(message)
                }
            }
            XCTAssertEqual(decoded, messages, "在第 \(cut) 个字节处切开")
            XCTAssertTrue(buffer.isEmpty)
        }
    }

    // MARK: proto

    func testNestedGroupsUpToTheDepthLimit() throws {
        func nested(_ depth: Int) -> Data {
            // 字段 1 的 group 套 depth 层：起始标记 (1<<3)|3 = 0x0B，结束标记 (1<<3)|4 = 0x0C。
            Data(repeating: 0x0B, count: depth) + Data(repeating: 0x0C, count: depth)
        }
        XCTAssertNoThrow(try CarLifeProto(parsing: nested(32)), "32 层：到顶")
        XCTAssertThrowsError(try CarLifeProto(parsing: nested(33)), "33 层：拒绝")
        XCTAssertThrowsError(try CarLifeProto(parsing: nested(5_000)), "很深的嵌套不会把栈撑爆")
    }

    func testMalformedProtoIsRejected() {
        let cases: [(String, [UInt8])] = [
            ("线类型 6", [0x0E]), ("线类型 7", [0x0F]), ("字段号 0", [0x00, 0x01]),
            ("varint 截断", [0x08, 0x80]),
            ("varint 超过 10 字节", [0x08] + [UInt8](repeating: 0xFF, count: 10) + [0x01]),
            ("varint 第 10 字节溢出", [0x08] + [UInt8](repeating: 0xFF, count: 9) + [0x02]),
            ("长度超出剩余", [0x0A, 0x05, 0x41]), ("长度大得离谱", [0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F]),
            ("fixed64 不够 8 字节", [0x09, 1, 2, 3]), ("fixed32 不够 4 字节", [0x0D, 1, 2]),
            ("group 没有结束", [0x0B, 0x08, 0x01]), ("group 结束标记对不上", [0x0B, 0x14]),
            ("标记只有一半", [0x80]),
        ]
        for (what, bytes) in cases {
            XCTAssertThrowsError(try CarLifeProto(parsing: Data(bytes)), what) {
                XCTAssertTrue($0 is ProtocolError, "\(what)：应抛协议错误，实际 \($0)")
            }
        }
    }

    func testValuesAtTheEdgesRoundTrip() throws {
        let wire = CarLifeProtoWriter()
            .number(1, Int64.max).number(2, Int64.min).number(3, 0).number(536_870_911, -1)
            .bytes(4, Data()).bytes(5, Data(repeating: 0xFF, count: 300)).data
        let parsed = try CarLifeProto(parsing: wire)
        XCTAssertEqual(parsed.number(1), Int64.max)
        XCTAssertEqual(parsed.number(2), Int64.min)
        XCTAssertEqual(parsed.number(3), 0)
        XCTAssertEqual(parsed.number(536_870_911), -1, "最大的字段号")
        XCTAssertEqual(parsed.bytes(4), Data())
        XCTAssertEqual(parsed.bytes(5)?.count, 300)
        // fixed32 / fixed64 字段跳过，不影响后面的字段。
        let mixed = Data([0x0D, 1, 2, 3, 4, 0x09, 1, 2, 3, 4, 5, 6, 7, 8, 0x10, 0x2A])
        XCTAssertEqual(try CarLifeProto(parsing: mixed).number(2), 42)
    }

    /// 字段号不在 protobuf 允许的范围里：这次写入被忽略，不崩（原先负数会直接崩掉进程）。
    func testWriterIgnoresFieldNumbersOutOfRange() throws {
        let base = CarLifeProtoWriter().number(1, 7)
        for field in [0, -1, Int.min, 536_870_912, Int.max] {
            XCTAssertEqual(base.number(field, 9).data, base.data, "number(\(field))")
            XCTAssertEqual(base.bytes(field, Data([1])).data, base.data, "bytes(\(field))")
            XCTAssertEqual(base.text(field, "x").data, base.data, "text(\(field))")
        }
        XCTAssertEqual(
            try CarLifeProto(parsing: base.number(-5, 1).number(2, 3).data).number(2), 3, "后面合法的写入照常")
    }

    func testNestedMessagesThatDoNotParseAreSkipped() throws {
        let wire = CarLifeProtoWriter()
            .bytes(2, CarLifeProtoWriter().text(1, "A").data)
            .bytes(2, Data([0x0A, 0x05, 0x41]))  // 里面是坏的
            .bytes(2, CarLifeProtoWriter().text(1, "B").data).data
        let messages = try CarLifeProto(parsing: wire).messages(2)
        XCTAssertEqual(messages.map { $0.text(1) }, ["A", "B"])
    }

    // MARK: AES-128-ECB（NIST SP 800-38A F.1.1 / F.1.2）

    private let nistKey = "2b7e151628aed2a6abf7158809cf4f3c"
    private let nistPlain =
        "6bc1bee22e409f96e93d7e117393172a" + "ae2d8a571e03ac9c9eb76fac45af8e51"
        + "30c81c46a35ce411e5fbc1191a0a52ef" + "f69f2445df4f9b17ad2b417be66c3710"
    private let nistCipher =
        "3ad77bb40d7a3660a89ecaf32466ef97" + "f5d3d58503b9699de785895a96fdbaaf"
        + "43b1cd7f598ece23881b00e3ed030688" + "7b0c785e27e8ad3f8223207104725dd4"

    func testFourBlockStandardVector() throws {
        let encrypted = try AES128ECB.encrypt(hex(nistPlain), key: hex(nistKey))
        XCTAssertEqual(encrypted.count, 80, "四块明文 + 一整块 PKCS#7 填充")
        XCTAssertEqual(encrypted.prefix(64), hex(nistCipher), "前四块与标准向量逐字节相同")
        XCTAssertEqual(try AES128ECB.decrypt(encrypted, key: hex(nistKey)), hex(nistPlain))
        // 每一块单独过分组函数也对得上（解密方向同样）。
        let schedule = AES128.expandKey([UInt8](hex(nistKey)))
        for block in 0..<4 {
            let plain = [UInt8](hex(nistPlain).subdata(in: (block * 16)..<(block * 16 + 16)))
            let cipher = [UInt8](hex(nistCipher).subdata(in: (block * 16)..<(block * 16 + 16)))
            XCTAssertEqual(AES128.encryptBlock(plain, schedule: schedule), cipher, "第 \(block + 1) 块加密")
            XCTAssertEqual(AES128.decryptBlock(cipher, schedule: schedule), plain, "第 \(block + 1) 块解密")
        }
    }

    func testEveryLengthRoundTripsWithPadding() throws {
        let key = hex(nistKey)
        for length in 0...70 {
            let plain = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
            let encrypted = try AES128ECB.encrypt(plain, key: key)
            XCTAssertEqual(encrypted.count, (length / 16 + 1) * 16, "长度 \(length)")
            XCTAssertEqual(try AES128ECB.decrypt(encrypted, key: key), plain, "长度 \(length)")
        }
    }

    func testDecryptRejectsBadLengthsPaddingAndKeys() throws {
        let key = hex(nistKey)
        let good = try AES128ECB.encrypt(Data([1, 2, 3]), key: key)
        XCTAssertThrowsError(try AES128ECB.decrypt(Data(), key: key), "空密文")
        XCTAssertThrowsError(try AES128ECB.decrypt(good.prefix(15), key: key), "不是 16 的倍数")
        XCTAssertThrowsError(try AES128ECB.decrypt(good + Data([0]), key: key))
        XCTAssertThrowsError(try AES128ECB.decrypt(hex(nistCipher).prefix(16), key: key), "解出来的不是合法填充")
        XCTAssertThrowsError(try AES128ECB.decrypt(good, key: key.prefix(15)), "密钥不是 16 字节")
        XCTAssertThrowsError(try AES128ECB.encrypt(Data([1]), key: key + Data([0])))
    }

    /// 填充的每一种坏法：直接造出解密后的最后一块，过分组加密得到「密文」，再让解密去拒绝。
    func testDecryptChecksEveryPaddingByte() throws {
        let key = hex(nistKey)
        let schedule = AES128.expandKey([UInt8](key))
        func ciphertext(lastBlock: [UInt8]) -> Data {
            Data(AES128.encryptBlock(lastBlock, schedule: schedule))
        }
        let body = [UInt8](repeating: 0x41, count: 14)

        XCTAssertEqual(
            try AES128ECB.decrypt(ciphertext(lastBlock: body + [0x02, 0x02]), key: key), Data(body),
            "合法：填充 2 个 2")
        XCTAssertEqual(
            try AES128ECB.decrypt(ciphertext(lastBlock: [UInt8](repeating: 16, count: 16)), key: key), Data(),
            "合法：整块都是填充")
        XCTAssertThrowsError(
            try AES128ECB.decrypt(ciphertext(lastBlock: body + [0x07, 0x02]), key: key), "声称填充 2 个，倒数第二个不是 2")
        XCTAssertThrowsError(
            try AES128ECB.decrypt(ciphertext(lastBlock: body + [0x02, 0x00]), key: key), "填充长度 0")
        XCTAssertThrowsError(
            try AES128ECB.decrypt(ciphertext(lastBlock: body + [0x11, 0x11]), key: key), "填充长度 17，超过一块")
        var almost = [UInt8](repeating: 16, count: 16)
        almost[0] = 15
        XCTAssertThrowsError(try AES128ECB.decrypt(ciphertext(lastBlock: almost), key: key), "整块填充里第一个字节不对")
    }

    // MARK: 内容加密

    func testCipherRefusesANewKeyOnceActive() throws {
        let cipher = CarLifeContentCipher()
        XCTAssertThrowsError(try cipher.activate(), "没有密钥不能启用")
        XCTAssertThrowsError(try cipher.install(key: Data(count: 15)))
        try cipher.install(key: hex(nistKey))
        XCTAssertNoThrow(try cipher.install(key: hex(nistKey)), "启用之前可以重新协商")
        try cipher.activate()
        XCTAssertThrowsError(try cipher.install(key: Data(repeating: 9, count: 16)), "启用之后密钥不能被悄悄换掉")

        // 换不掉：仍然用原来那把加密。
        let sealed = cipher.seal(CarLifeMessage(channel: 1, id: 65_540, payload: Data([1, 2, 3])))
        XCTAssertEqual(try AES128ECB.decrypt(sealed.payload, key: hex(nistKey)), Data([1, 2, 3]))
    }

    func testCipherLeavesExemptAndEmptyMessagesAlone() throws {
        let cipher = CarLifeContentCipher()
        let message = CarLifeMessage(channel: 1, id: 65_540, payload: Data([1, 2, 3]))
        XCTAssertEqual(cipher.seal(message), message, "启用之前不加密")
        try cipher.install(key: hex(nistKey))
        XCTAssertEqual(cipher.seal(message), message, "只是装了密钥、还没启用：不加密")
        try cipher.activate()

        let version = CarLifeMessage(channel: 1, id: 98_305, payload: Data([8, 4]))
        XCTAssertEqual(cipher.seal(version), version, "版本协商消息不加密")
        XCTAssertEqual(try cipher.open(version), version)
        let heartbeat = CarLifeMessage(channel: 2, id: 131_074)
        XCTAssertEqual(cipher.seal(heartbeat), heartbeat, "空载荷不加密")

        let sealed = cipher.seal(message)
        XCTAssertNotEqual(sealed.payload, message.payload)
        XCTAssertEqual(sealed.payload.count, 16)
        XCTAssertEqual(try cipher.open(sealed), message)
        XCTAssertEqual(try cipher.transform(message, encrypt: true), sealed, "旧接口与新接口一致")
        XCTAssertEqual(try cipher.transform(sealed, encrypt: false), message)
        XCTAssertThrowsError(try cipher.open(message), "启用之后收到没加密的载荷：解不开，报错")
    }

    // MARK: 会话状态机

    private func sends(_ outputs: [CarLifeSession.Output]) -> [CarLifeMessage] {
        outputs.compactMap {
            if case .send(let message) = $0 { return message }
            return nil
        }
    }

    /// 3.x 车机（不用认证）跑到开始投屏。
    private func startLegacy(_ session: CarLifeSession) throws {
        _ = try session.receive(
            CarLifeMessage(channel: 1, id: 98_305, payload: CarLifeProtoWriter().number(1, 1).data))
        _ = try session.receive(
            CarLifeMessage(
                channel: 2, id: 98_311, payload: CarLifeProtoWriter().number(1, 800).number(2, 480).data))
        _ = try session.receive(CarLifeMessage(channel: 1, id: 98_313))
    }

    func testMessagesOnChannelsThatDoNotExistAreRejected() {
        for channel in [0, -1, 8, 100] {
            let session = CarLifeSession(width: 1280, height: 720, maxFPS: 30, random: { Data(count: $0) })
            XCTAssertThrowsError(
                try session.receive(
                    CarLifeMessage(
                        channel: channel, id: 98_305, payload: CarLifeProtoWriter().number(1, 4).data)),
                "通道 \(channel)")
        }
        let session = CarLifeSession(width: 1280, height: 720, maxFPS: 30, random: { Data(count: $0) })
        for channel in 1...7 {
            XCTAssertNoThrow(
                try session.receive(CarLifeMessage(channel: channel, id: 131_074)), "通道 \(channel) 的心跳")
        }
    }

    /// 宽高给成 0 或负数时，触控坐标仍然是 0…1 之间的有限数。原先宽高为 0、触点又正好在 0 时，0 除以 0 得到非数。
    func testDegenerateOutputSizeStillYieldsFiniteTouchCoordinates() throws {
        for (width, height) in [(0, 0), (0, 720), (1280, 0), (-5, 720), (1280, -1)] {
            for (x, y) in [(UInt8(0), UInt8(0)), (100, 50)] {
                let session = CarLifeSession(
                    width: width, height: height, maxFPS: 30, random: { Data(count: $0) })
                try startLegacy(session)
                // raw 触控：按下 (x, y)。
                let outputs = try session.receive(
                    CarLifeMessage(channel: 6, id: 425_998, payload: Data([0, 0, 0, 0, 0, 0, x, 0, y])))
                guard case .event(.touches(let points))? = outputs.last, let point = points.first else {
                    return XCTFail("应有一个触点")
                }
                let what = "输出 \(width)x\(height)，触点 (\(x), \(y))"
                XCTAssertTrue(point.x.isFinite && (0...1).contains(point.x), "\(what)：x = \(point.x)")
                XCTAssertTrue(point.y.isFinite && (0...1).contains(point.y), "\(what)：y = \(point.y)")
            }
        }
    }

    /// 帧率上限给成 0 或负数时按 1 算：协商出的帧率至少是 1，回给车机的也是。
    func testDegenerateFrameRateIsAtLeastOne() throws {
        for maxFPS in [0, -30] {
            let session = CarLifeSession(
                width: 1280, height: 720, maxFPS: maxFPS, random: { Data(count: $0) })
            XCTAssertEqual(session.fps, 1, "还没协商时")
            _ = try session.receive(
                CarLifeMessage(channel: 1, id: 98_305, payload: CarLifeProtoWriter().number(1, 1).data))
            let outputs = try session.receive(
                CarLifeMessage(
                    channel: 2, id: 98_311,
                    payload: CarLifeProtoWriter().number(1, 800).number(2, 480).number(3, 60).data))
            XCTAssertEqual(session.fps, 1, "车机要 60，上限是 1")
            let reply = try XCTUnwrap(sends(outputs).first { $0.id == 65_544 })
            XCTAssertEqual(try CarLifeProto(parsing: reply.payload).number(3), 1)
        }
    }

    /// 3.x 车机只收一次参数集。第一个关键帧没带参数集时不能算「已经发过」，否则车机永远拿不到。
    func testLegacyProfileSendsParameterSetsWithTheFirstKeyframeThatHasThem() throws {
        let session = CarLifeSession(width: 1280, height: 720, maxFPS: 30, random: { Data(count: $0) })
        try startLegacy(session)
        let startCode = Data([0, 0, 0, 1])
        let (sps, pps, idr) = (
            Data([0x67, 0x42, 0x00, 0x1F]), Data([0x68, 0xCE, 0x3C]), Data([0x65, 0x88, 0x01])
        )

        let bare = sends(session.video(picture: [idr], keyframe: true, parameterSets: []))
        XCTAssertEqual(bare[0].payload, startCode + idr, "这一帧没有参数集可带")
        let withSets = sends(session.video(picture: [idr], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(withSets[0].payload, startCode + sps + startCode + pps + startCode + idr, "下一帧有了：带上")
        let later = sends(session.video(picture: [idr], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(later[0].payload, startCode + idr, "发过一次之后不再带")
    }

    /// 加密生效之后，出站的每一条带载荷的消息都是密文——视频帧也是。
    func testEverythingSentAfterEncryptionIsCiphertext() throws {
        let key = fixedRandom(16)
        let session = CarLifeSession(width: 1280, height: 720, maxFPS: 30, random: fixedRandom)
        func receive(_ id: Int, _ payload: Data = Data(), channel: Int = 1) throws -> [CarLifeSession.Output]
        {
            try session.receive(CarLifeMessage(channel: channel, id: id, payload: payload))
        }
        _ = try receive(98_305, CarLifeProtoWriter().number(1, 4).data)
        _ = try receive(98_307)
        _ = try receive(98_376, CarLifeProtoWriter().text(1, "2.0;abc123").data)
        _ = try receive(98_378, CarLifeProtoWriter().number(1, 1).data)
        _ = try receive(98_380)
        let spki =
            "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDMOMCNCvrdxpwayTSikDZU8mZ36pVpeoPW9FqKxd6FaTst"
            + "xssRU/exWfXY+EpqX5GenHpFbwhsYMEoYPEMopJxymveUa1uOGd3CkRS5PniWTrwIKApPaakuqQe39QIhEXJ"
            + "spQ95RhLVYwJczcArFA12tnGuMHMEHgYfrdrw3pTYQIDAQAB"
        _ = try receive(98_411, CarLifeProtoWriter().text(1, spki).data)
        _ = try receive(98_413)
        _ = try receive(98_415)

        func sealed(_ payload: Data) throws -> Data { try AES128ECB.encrypt(payload, key: key) }
        let display = try receive(
            98_311, sealed(CarLifeProtoWriter().number(1, 800).number(2, 480).data), channel: 2)
        _ = try receive(98_313)
        let idr = Data([0x65, 0x88, 0x01])
        let video = session.video(picture: [idr], keyframe: true, parameterSets: [])
        for message in sends(display) + sends(video) {
            XCTAssertEqual(message.payload.count % 16, 0, "消息 \(message.id) 的载荷应是整块的密文")
            XCTAssertNoThrow(try AES128ECB.decrypt(message.payload, key: key), "消息 \(message.id) 能用协商的密钥解开")
        }
        let frame = try XCTUnwrap(sends(video).first)
        XCTAssertEqual(try AES128ECB.decrypt(frame.payload, key: key), Data([0, 0, 0, 1]) + idr)
        // 心跳没有载荷，不加密。
        XCTAssertEqual(sends(session.heartbeat(hasVideoChannel: true)).first?.payload, Data())
    }
}
