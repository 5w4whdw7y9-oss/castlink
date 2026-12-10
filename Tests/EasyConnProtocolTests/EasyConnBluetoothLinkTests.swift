import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连「蓝牙建网」线上的字节：特征怎么选、帧、分片、重组。
final class EasyConnBluetoothLinkTests: XCTestCase {
    private typealias Link = EasyConnBluetooth
    private typealias Event = EasyConnBluetooth.Reassembler.Event

    private func hex(_ data: Data?) -> String {
        (data ?? Data()).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func wire(_ command: UInt8, _ text: String) throws -> Data {
        try XCTUnwrap(Link.encode(Link.Frame(command: command, payload: Data(text.utf8))))
    }

    // MARK: - 帧

    /// 建网请求（空内容）整帧固定为 `24 50 04 70 0A`。
    func testTheBuildNetRequestIsTheFiveBytesFromTheDocument() {
        XCTAssertEqual(hex(Link.encode(Link.requestBuildNet)), "24 50 04 70 0a")
    }

    /// 一帧 = `$`、命令号、长度（内容长度 + 4）、内容、校验（前面所有字节的异或）、换行。
    func testAFrameIsHeadCommandLengthPayloadChecksumTail() throws {
        let encoded = try XCTUnwrap(Link.encode(Link.Frame(command: 0x30, payload: Data([0x7B, 0x7D]))))
        XCTAssertEqual(hex(encoded), "24 30 06 7b 7d 14 0a", "0x24 ^ 0x30 ^ 0x06 ^ 0x7b ^ 0x7d = 0x14")
        XCTAssertEqual(encoded.count, 2 + Link.overhead)
    }

    /// 内容最多 251 字节（长度那一格到 255 为止）；再长编不了。
    func testThePayloadFitsUpTo251Bytes() throws {
        let longest = try XCTUnwrap(
            Link.encode(Link.Frame(command: 1, payload: Data(repeating: 0x41, count: 251))))
        XCTAssertEqual(longest.count, 256)
        XCTAssertEqual(longest[2], 255)
        XCTAssertNil(Link.encode(Link.Frame(command: 1, payload: Data(repeating: 0x41, count: 252))))
    }

    // MARK: - 分片

    /// 每块最多 20 字节，一次能写得更多也不多切；能写得少就按少的来；至少 1。
    func testChunksAreAtMostTwentyBytesWhateverTheLinkAllows() {
        let bytes = Data((0..<45).map { UInt8(0x41 + $0) })
        XCTAssertEqual(Link.chunks(of: bytes, maximumChunk: 182).map(\.count), [20, 20, 5])
        XCTAssertEqual(Link.chunks(of: bytes, maximumChunk: 20).map(\.count), [20, 20, 5])
        XCTAssertEqual(Link.chunks(of: bytes, maximumChunk: 18).map(\.count), [18, 18, 9])
        XCTAssertEqual(Link.chunks(of: bytes, maximumChunk: 0).count, 45)
        XCTAssertEqual(Link.chunks(of: bytes, maximumChunk: 182).reduce(Data(), +), bytes, "拼回去一个字节不差")
        XCTAssertEqual(Link.chunks(of: Data(), maximumChunk: 20), [])
    }

    /// 除了头一块，哪一块都不以 `$` 开头：内容里的 `$` 正好落在块首时，上一块少切一个字节。
    /// 接收端要是按「块首是 `$` 就当新一帧、丢弃先前缓冲」来收，这样才不会把自己这一帧扔掉。连着一整块都是 `$` 时避不开，照切。
    func testNoChunkAfterTheFirstStartsWithADollar() throws {
        // 第 20 个字节（下标 20）正好是 `$`。
        let frame = try wire(0x52, #"{"pwd":"012345678$abc","ssid":"x"}"#)
        XCTAssertEqual(frame[20], 0x24, "前提：`$` 落在第二块的块首")
        let chunks = Link.chunks(of: frame, maximumChunk: 20)
        XCTAssertEqual(chunks.map(\.count), [19, 20])
        XCTAssertEqual(chunks.reduce(Data(), +), frame)
        XCTAssertTrue(chunks.dropFirst().allSatisfy { $0.first != 0x24 })

        // 两个 `$` 连着落在块首：退两个字节。
        let double = try wire(0x52, #"{"pwd":"01234567$$abc","ssid":"x"}"#)
        XCTAssertEqual([double[19], double[20]], [0x24, 0x24])
        let cut = Link.chunks(of: double, maximumChunk: 20)
        XCTAssertEqual(cut.map(\.count), [18, 20, 1])
        XCTAssertTrue(cut.dropFirst().allSatisfy { $0.first != 0x24 })

        // 一整块都是 `$`：避不开，照 20 字节切，一个字节不差。
        let run = Data([0x41]) + Data(repeating: 0x24, count: 60)
        let unavoidable = Link.chunks(of: run, maximumChunk: 20)
        XCTAssertEqual(unavoidable.reduce(Data(), +), run)
        XCTAssertTrue(unavoidable.allSatisfy { $0.count <= 20 && !$0.isEmpty })

        // 随便什么内容：拼回去一个字节不差，每块不超过上限，不以 `$` 开头的规矩只在避不开时破。
        var generator = SeededGenerator()
        for _ in 0..<500 {
            let bytes = Data(
                (0..<Int.random(in: 0...256, using: &generator)).map { _ in
                    Bool.random(using: &generator) ? 0x24 : UInt8.random(in: 0...255, using: &generator)
                })
            let size = Int.random(in: 1...30, using: &generator)
            let pieces = Link.chunks(of: bytes, maximumChunk: size)
            let limit = min(size, 20)
            XCTAssertEqual(pieces.reduce(Data(), +), bytes)
            XCTAssertTrue(pieces.allSatisfy { !$0.isEmpty && $0.count <= limit })
            var offset = 0
            for piece in pieces {
                if offset > 0, piece.first == 0x24 {
                    // 破了规矩的块：它前面那一块除了头一个字节全是 `$`，退不出来。
                    XCTAssertGreaterThanOrEqual(offset, limit)
                    XCTAssertTrue(
                        bytes[(offset - limit + 1)..<offset].allSatisfy { $0 == 0x24 },
                        "块首是 `$` 而前面明明退得出来：\([UInt8](bytes)) 每块 \(size)")
                }
                offset += piece.count
            }
        }
    }

    // MARK: - 重组

    /// 一帧怎么切都拼得回来：整帧一块、20 字节一块、一个字节一块、两帧粘在一块里。
    func testFramesComeBackHoweverTheChunksAreCut() throws {
        let first = try wire(0x30, #"{"uuid":"HU-1","supportFunction":3}"#)
        let second = try wire(0x50, #"{"status":1}"#)
        let expected: [Event] = [
            .frame(Link.Frame(command: 0x30, payload: Data(#"{"uuid":"HU-1","supportFunction":3}"#.utf8))),
            .frame(Link.Frame(command: 0x50, payload: Data(#"{"status":1}"#.utf8))),
        ]
        for size in [1, 2, 7, 20, 64, 512] {
            var reassembler = Link.Reassembler()
            var events: [Event] = []
            let stream = [UInt8](first + second)
            for start in stride(from: 0, to: stream.count, by: size) {
                events += reassembler.receive(Data(stream[start..<min(start + size, stream.count)]))
            }
            XCTAssertEqual(events, expected, "每块 \(size) 字节")
            XCTAssertEqual(reassembler.pendingBytes, 0)
        }
    }

    /// 内容里的 `$` 正好落在块首，不会把自己这一帧扔掉。
    func testADollarAtTheStartOfAChunkInsideAFrameDoesNotRestartIt() throws {
        let frame = try wire(0x30, #"{"pwd":"ab$cd","uuid":"x"}"#)
        let cut = try XCTUnwrap(frame.firstIndex(of: 0x24, after: 0))
        var reassembler = Link.Reassembler()
        XCTAssertEqual(reassembler.receive(frame.prefix(cut)), [])
        XCTAssertEqual(
            reassembler.receive(frame.suffix(from: cut)),
            [.frame(Link.Frame(command: 0x30, payload: Data(#"{"pwd":"ab$cd","uuid":"x"}"#.utf8)))])
    }

    /// 一帧没发完，对方就从下一块的块首开始发新的一帧：没发完的那一帧不要了，新的一帧照收。
    func testAFrameAbandonedHalfwayGivesWayToTheNextOneStartingAChunk() throws {
        let abandoned = try wire(0x30, #"{"uuid":"this one is never finished"}"#)
        let next = try wire(0x50, #"{"status":2}"#)
        var reassembler = Link.Reassembler()
        XCTAssertEqual(reassembler.receive(abandoned.prefix(20)), [])
        XCTAssertEqual(
            reassembler.receive(next),
            [.rejected(.abandoned), .frame(Link.Frame(command: 0x50, payload: Data(#"{"status":2}"#.utf8)))])
        XCTAssertEqual(reassembler.pendingBytes, 0)

        // 新的一帧自己也分了几块：收齐的那一块才认出来。
        var slow = Link.Reassembler()
        XCTAssertEqual(slow.receive(abandoned.prefix(20)), [])
        XCTAssertEqual(slow.receive(next.prefix(10)), [])
        XCTAssertEqual(
            slow.receive(next.suffix(from: 10)),
            [.rejected(.abandoned), .frame(Link.Frame(command: 0x50, payload: Data(#"{"status":2}"#.utf8)))])
    }

    /// 校验不对、帧尾不对、长度比 4 小的都丢掉，从下一个 `$` 重新找；后面跟着的好帧照收。
    func testBrokenFramesAreDroppedAndTheNextGoodOneIsStillRead() throws {
        let good = try wire(0x50, #"{"status":0}"#)
        let goodEvent = Event.frame(Link.Frame(command: 0x50, payload: Data(#"{"status":0}"#.utf8)))

        var badChecksum = [UInt8](try wire(0x30, "{}"))
        badChecksum[badChecksum.count - 2] ^= 0x01
        var one = Link.Reassembler()
        XCTAssertEqual(one.receive(Data(badChecksum) + good), [.rejected(.checksum), goodEvent])

        var badTail = [UInt8](try wire(0x30, "{}"))
        badTail[badTail.count - 1] = 0x0D
        var two = Link.Reassembler()
        XCTAssertEqual(two.receive(Data(badTail) + good), [.rejected(.tail), goodEvent])

        var three = Link.Reassembler()
        XCTAssertEqual(three.receive(Data([0x24, 0x30, 0x03]) + good), [.rejected(.length), goodEvent])

        // 帧前面的杂字节不算一段，直接跳过。
        var four = Link.Reassembler()
        XCTAssertEqual(four.receive(Data([0x00, 0xFF, 0x0A]) + good), [goodEvent])
    }

    /// 凑不成帧的字节不会一直攒着：声称很长、却一直不来帧尾的帧头，等够它说的长度就判了不对；攒着的
    /// 永远不到一帧的最长（256 字节）。之后的好帧照收。
    func testBytesThatNeverMakeAFrameAreNotKeptForever() throws {
        var reassembler = Link.Reassembler()
        var events = reassembler.receive(Data([0x24, 0x30, 0xFF]))
        for _ in 0..<40 {
            events += reassembler.receive(Data(repeating: 0x41, count: 20))
            XCTAssertLessThan(reassembler.pendingBytes, 256)
        }
        XCTAssertEqual(events, [.rejected(.checksum)], "那个假帧头等够 256 字节就判了，没有一直等下去")
        XCTAssertEqual(reassembler.pendingBytes, 0, "后面没有帧头的字节不留")

        // 全是 `$` 的一大块：一个一个判掉，剩下的不够一帧。
        _ = reassembler.receive(Data(repeating: 0x24, count: 2000))
        XCTAssertLessThan(reassembler.pendingBytes, 256)
        XCTAssertEqual(
            reassembler.receive(Data([0x0A]) + (try wire(0x50, "{}"))).last,
            .frame(Link.Frame(command: 0x50, payload: Data("{}".utf8))))
    }

    /// 随便什么字节都不崩；好帧夹在杂字节中间、被切成随便多大的块，都一条不少地读出来。
    func testRandomBytesNeverCrashAndGoodFramesSurviveNoise() throws {
        var generator = SeededGenerator()
        for round in 0..<300 {
            var reassembler = Link.Reassembler()
            var stream: [UInt8] = []
            var sent: [Link.Frame] = []
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                // 杂字节里不放 `$`：放了的话它可能和后面的字节凑成一个「没收完的帧」，把好帧吞进去等——
                // 那种情形由上面「放弃了的帧」那一条管。
                let noise = (0..<Int.random(in: 0...12, using: &generator)).map { _ in
                    UInt8.random(in: 0...255, using: &generator)
                }.filter { $0 != 0x24 }
                stream += noise
                let payload = Data(
                    (0..<Int.random(in: 0...60, using: &generator)).map { _ in
                        UInt8.random(in: 0...255, using: &generator)
                    })
                let frame = Link.Frame(
                    command: UInt8.random(in: 0...255, using: &generator), payload: payload)
                sent.append(frame)
                stream += [UInt8](try XCTUnwrap(Link.encode(frame)))
            }
            var received: [Link.Frame] = []
            var index = 0
            while index < stream.count {
                let size = Int.random(in: 1...40, using: &generator)
                for event in reassembler.receive(Data(stream[index..<min(index + size, stream.count)])) {
                    if case .frame(let frame) = event { received.append(frame) }
                }
                index += size
            }
            XCTAssertEqual(received, sent, "第 \(round) 轮")
        }
        for _ in 0..<200 {
            var reassembler = Link.Reassembler()
            for _ in 0..<20 {
                let chunk = Data(
                    (0..<Int.random(in: 0...64, using: &generator)).map { _ in
                        UInt8.random(in: 0...255, using: &generator)
                    })
                _ = reassembler.receive(chunk)
                XCTAssertLessThan(reassembler.pendingBytes, 256)
            }
        }
    }

    // MARK: - 内容的变换（只有 `b364` 一条特征的那种摆法）

    /// `b364` 载荷变换的固定对照向量：明文与变换后的线上文本。
    private static let documented: [(plain: String, wire: String)] = [
        ("A", "pEWW"), ("{}", "uU4W"), ("abc", "LMpi"),
        (
            #"{"phoneType":1,"phoneID":"test-id"}"#,
            "uKpE6Yx8mva+0YZGU6JFauL9V/+n74wGUVp4meD4KMnBau4W"
        ),
        (
            #"{"uuid":"HU-01","supportFunction":3,"blesdk":2}"#,
            "uKpvJMnBa69G7nZC5iJGKGpdJeLEVUp4Au58LUacV/OGU6gFa=pFmeDB6KAs5u4W"
        ),
        // 「请建网」的两种回答。头一种是车机答的「在办」，其 `=` 紧挨着补位的 `W`——
        // `=` 是表里的有效字符，不是补位。
        (#"{"status":-1}"#, "uKpdJY04JegGUV43=EWW"),
        (
            #"{"status":1,"carNetDeviceInfo":{"ssid":"Car-AP","pwd":"12345678"}}"#,
            "uKpdJY04JegGU6JFa=Do0J+nJBanJ=nim4n8m=TGUuFG0UDcmGAsaJDo0VvLDGAFauLemGAsa6Jk5lwvZ6fOauvx"
        ),
    ]

    func testTheDocumentedExamplesTransformBothWays() {
        for example in Self.documented {
            let plain = Data(example.plain.utf8)
            XCTAssertEqual(String(decoding: Link.Transform.encode(plain), as: UTF8.self), example.wire)
            XCTAssertEqual(Link.Transform.decode(Data(example.wire.utf8)), plain, example.plain)
        }
        XCTAssertEqual(Link.Transform.encode(Data()), Data(), "空的还是空的")
        XCTAssertEqual(Link.Transform.decode(Data()), Data())
    }

    /// 整帧：长度和校验按变换之后的字节算；空内容不变换（建网请求还是那 5 个字节）。
    func testTheDocumentedWholeFramesComeOut() throws {
        func frame(_ text: String) throws -> Data {
            try XCTUnwrap(
                Link.encode(Link.Frame(command: 0x30, payload: Data(text.utf8)), coding: .transformed))
        }
        XCTAssertEqual(hex(try frame("A")), "24 30 08 70 45 57 57 29 0a")
        XCTAssertEqual(hex(try frame("{}")), "24 30 08 75 55 34 57 5f 0a")
        XCTAssertEqual(hex(try frame("abc")), "24 30 08 4c 4d 70 69 04 0a")
        let ask = try frame(#"{"phoneType":1,"phoneID":"test-id"}"#)
        XCTAssertEqual(ask.count, 53)
        XCTAssertEqual(hex(ask.prefix(6)), "24 30 34 75 4b 70")
        XCTAssertEqual(hex(ask.suffix(5)), "75 34 57 42 0a")
        let answer = try frame(#"{"uuid":"HU-01","supportFunction":3,"blesdk":2}"#)
        XCTAssertEqual(answer.count, 69)
        XCTAssertEqual(hex(answer.prefix(6)), "24 30 44 75 4b 70")
        XCTAssertEqual(hex(answer.suffix(6)), "35 75 34 57 1b 0a")
        XCTAssertEqual(hex(Link.encode(Link.requestBuildNet, coding: .transformed)), "24 50 04 70 0a")
        // 车机对「请建网」的两种回答（命令号 0x50）。
        func reply(_ text: String) throws -> Data {
            try XCTUnwrap(
                Link.encode(Link.Frame(command: 0x50, payload: Data(text.utf8)), coding: .transformed))
        }
        XCTAssertEqual(
            hex(try reply(#"{"status":-1}"#)),
            "24 50 18 75 4b 70 64 4a 59 30 34 4a 65 67 47 55 56 34 33 3d 45 57 57 22 0a")
        let network = try reply(#"{"status":1,"carNetDeviceInfo":{"ssid":"Car-AP","pwd":"12345678"}}"#)
        XCTAssertEqual(network.count, 93)
        XCTAssertEqual(hex(network.prefix(6)), "24 50 5c 75 4b 70")
        XCTAssertEqual(hex(network.suffix(5)), "75 76 78 71 0a")
    }

    /// 重组器拼出来的是线上的样子；变回来之后才是内容。明文的摆法原样过。
    func testAFrameOffTheWireIsTurnedBackIntoItsContent() throws {
        let content = Link.Frame(
            command: 0x30, payload: Data(#"{"uuid":"HU-01","supportFunction":3,"blesdk":2}"#.utf8))
        let wire = try XCTUnwrap(Link.encode(content, coding: .transformed))
        var reassembler = Link.Reassembler()
        var events: [Event] = []
        for chunk in Link.chunks(of: wire, maximumChunk: 20) { events += reassembler.receive(chunk) }
        guard case .frame(let offTheWire)? = events.first, events.count == 1 else {
            return XCTFail("\(events)")
        }
        XCTAssertNotEqual(offTheWire, content, "线上的内容不是明文")
        XCTAssertEqual(Link.decoded(offTheWire, coding: .transformed), content)
        XCTAssertEqual(Link.decoded(content, coding: .plain), content)
        XCTAssertEqual(Link.decoded(Link.requestBuildNet, coding: .transformed), Link.requestBuildNet)
        // 帧是齐的，可内容不是变换过的样子（长度不是 4 的倍数）：变不回来。
        XCTAssertNil(Link.decoded(Link.Frame(command: 0x30, payload: Data("abc".utf8)), coding: .transformed))
    }

    func testWhatCannotBeTurnedBackIsRefused() {
        for bad in ["pEW", "pEWWp", "pE!W", "WWWW", "pWWW", "pEWp", "pEWWpEWW", "pE W", "====W"] {
            XCTAssertNil(Link.Transform.decode(Data(bad.utf8)), bad)
        }
        // `=` 是表里的字符，不是补位；`W` 才是补位，而且只能在最后一组的末尾。
        XCTAssertNotNil(Link.Transform.decode(Data("====".utf8)))
        XCTAssertNotNil(Link.Transform.decode(Data("LMpipEWW".utf8)))
    }

    func testAnyBytesSurviveTheRoundTripAndTheWireIsFourThirds() {
        var generator = SystemRandomNumberGenerator()
        for length in Array(0...40) + [100, 185, 186, 187, 251] {
            let plain = Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            let wire = Link.Transform.encode(plain)
            XCTAssertEqual(wire.count, (length + 2) / 3 * 4, "\(length)")
            XCTAssertEqual(Link.Transform.decode(wire), plain, "\(length)")
        }
    }

    /// 变换之后要放得进一帧（251 字节）：变换之前最长 186 字节。
    func testTheLongestContentThatStillFitsOnceTransformed() {
        XCTAssertEqual(Link.Transform.maximumPlainPayload, 186)
        let fits = Link.Frame(command: 0x30, payload: Data(repeating: 0x41, count: 186))
        XCTAssertEqual(Link.encode(fits, coding: .transformed)?.count, 248 + Link.overhead)
        let tooLong = Link.Frame(command: 0x30, payload: Data(repeating: 0x41, count: 187))
        XCTAssertNil(Link.encode(tooLong, coding: .transformed))
        XCTAssertNotNil(Link.encode(tooLong), "明文的摆法放得下")
    }

    // MARK: - 特征怎么选

    /// 三种特征摆法按优先级选择（先看 `b364`）：`b364` 一条又写又通知——内容另经一层变换，
    /// 写和通知都在它上面；`b363` 写 + `b364` 通知；`b362` 又写又通知。对不上的返回 nil。标识不分大小写。
    func testWhichCharacteristicsToWriteAndListenOn() {
        func characteristic(_ uuid: String, notifies: Bool, writes: Bool) -> Link.Characteristic {
            Link.Characteristic(uuid: uuid, notifies: notifies, writes: writes)
        }
        let (b362, b363, b364) = (Link.characteristicB362, Link.characteristicB363, Link.characteristicB364)
        XCTAssertEqual(
            Link.wiring(of: [characteristic(b362.lowercased(), notifies: true, writes: true)]),
            .plain(write: b362, notify: b362))
        XCTAssertEqual(
            Link.wiring(of: [
                characteristic(b364, notifies: true, writes: false),
                characteristic(b363, notifies: false, writes: true),
            ]), .plain(write: b363, notify: b364))
        let alone = Link.wiring(of: [characteristic(b364.lowercased(), notifies: true, writes: true)])
        XCTAssertEqual(alone, .transformed(characteristic: b364))
        XCTAssertEqual(alone?.coding, .transformed)
        XCTAssertEqual(Link.Wiring.plain(write: b363, notify: b364).coding, .plain)
        // 三条都在且 `b364` 可写时须优先走变换模式，而非明文 `b362`。
        let all = [
            characteristic(b362, notifies: true, writes: true),
            characteristic(b363, notifies: false, writes: true),
            characteristic(b364, notifies: true, writes: true),
        ]
        XCTAssertEqual(Link.wiring(of: all), .transformed(characteristic: b364))
        // 三条都在、`b364` 只能通知：`b363` 写 + `b364` 通知，排在 `b362` 前面。
        let listening = all.dropLast() + [characteristic(b364, notifies: true, writes: false)]
        XCTAssertEqual(Link.wiring(of: Array(listening)), .plain(write: b363, notify: b364))
        // `b364` 不能通知（或者没有能写的 `b363`）：才轮到 `b362`。
        XCTAssertEqual(
            Link.wiring(of: [all[0], all[1], characteristic(b364, notifies: false, writes: true)]),
            .plain(write: b362, notify: b362))
        XCTAssertEqual(
            Link.wiring(of: [all[0], characteristic(b364, notifies: true, writes: false)]),
            .plain(write: b362, notify: b362))
        XCTAssertNil(
            Link.wiring(
                of: [characteristic(b362, notifies: true, writes: false)] + all.dropFirst().dropLast()))
        // 对不上的。
        XCTAssertNil(Link.wiring(of: []))
        XCTAssertNil(Link.wiring(of: [characteristic(b363, notifies: false, writes: true)]))
        XCTAssertNil(Link.wiring(of: [characteristic(b364, notifies: true, writes: false)]))
        XCTAssertNil(Link.wiring(of: [characteristic(b364, notifies: false, writes: true)]))
        XCTAssertNil(
            Link.wiring(of: [
                characteristic("00002A28-0000-1000-8000-00805F9B34FB", notifies: true, writes: true)
            ]))
        XCTAssertEqual(Link.service, "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    }
}

extension Data {
    /// 从 `offset` 之后找第一个等于 `byte` 的位置。
    fileprivate func firstIndex(of byte: UInt8, after offset: Int) -> Int? {
        ((offset + 1)..<count).first { self[startIndex + $0] == byte }
    }
}
