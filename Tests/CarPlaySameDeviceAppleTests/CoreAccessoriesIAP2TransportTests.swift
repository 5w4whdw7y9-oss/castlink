#if canImport(ObjectiveC) && canImport(Security)
import CoreAccessoriesBridge
import XCTest

@testable import CarPlaySameDeviceApple

/// 这里只测不碰系统接口的部分：错误码怎么归类、失败写成什么字样、没 start 时的行为。
/// `start` 本身会真的去找系统的配件服务建连接，不在开发机上跑——那一步只在真机上验。
final class CoreAccessoriesIAP2TransportTests: XCTestCase {
    private typealias Transport = CoreAccessoriesIAP2Transport

    /// 数字是桥的头文件里 `CLKCoreAccessoriesErrorCode` 的取值，诊断里的 `bridgeCode` 记的也是它，所以写死在这里：
    /// 2–4 接口不在，5 系统不给连接，6 系统不给端点，7 系统抛异常，1 已经 start 过。
    func testBridgeCodesSortIntoTheThreeCausesThatMustBeToldApart() {
        let expected: [Int: Transport.StartFailureReason] = [
            2: .unavailable, 3: .unavailable, 4: .unavailable,
            5: .connectionRefused,
            6: .endpointRefused,
            7: .exception,
            1: .alreadyStarted,
        ]
        for (code, reason) in expected {
            XCTAssertEqual(Transport.startFailureReason(bridgeCode: code), reason, "桥的错误码 \(code)")
        }
    }

    func testACodeThisLayerDoesNotKnowIsNotReportedAsMissingInterface() {
        XCTAssertEqual(Transport.startFailureReason(bridgeCode: 4242), .exception)
        XCTAssertEqual(Transport.startFailureReason(bridgeCode: 0), .exception)
    }

    /// 诊断里的代号是给人和脚本认的，改了就对不上以前的记录。
    func testReasonCodesWrittenToDiagnosticsAreStable() {
        XCTAssertEqual(
            Transport.StartFailureReason.allCases.map(\.rawValue),
            ["unavailable", "connection_refused", "endpoint_refused", "exception", "already_started"])
    }

    /// 上层把 `"\(error)"` 原样记进诊断，所以代号要在最前面。
    func testAStartFailureReadsAsItsCodeFollowedByTheDetail() {
        let failure = Transport.Failure.start(.connectionRefused, detail: "系统没给连接")
        XCTAssertEqual("\(failure)", "connection_refused｜系统没给连接")
        XCTAssertEqual(failure.startReason, .connectionRefused)
        XCTAssertNil(Transport.Failure.notStarted.startReason)
        XCTAssertNil(Transport.Failure.sendFailed("x").startReason)
    }

    func testSendingBeforeStartIsRefusedWithoutTouchingTheSystem() async {
        let traced = TraceLog()
        let transport = Transport(trace: traced.record)
        do {
            try await transport.send(Data([0xFF, 0x5A]))
            XCTFail("没 start 就发，应当报错")
        } catch let failure as Transport.Failure {
            guard case .notStarted = failure else { return XCTFail("报的是 \(failure)") }
        } catch {
            XCTFail("报的是 \(error)")
        }
        XCTAssertEqual(traced.topics, [])
    }

    func testStoppingBeforeStartDoesNothing() async {
        let traced = TraceLog()
        let transport = Transport(trace: traced.record)
        await transport.stop()
        await transport.stop()
        XCTAssertEqual(traced.topics, [])
    }
}

/// 系统把手机那一侧发来的数据交给桥的那个回调。第一次真机跑就崩在这里：系统按「两个字符串、再一个数据」
/// 三个参数调它，桥当时声明成只收一个数据对象，把第一个字符串当数据用了。
/// 这里照系统的调法调这个回调，不连系统服务。
final class CoreAccessoriesDataCallbackTests: XCTestCase {
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var data: [Data] = []
        private var reasons: [CLKCoreAccessoriesDropReason] = []
        private var texts: [String] = []

        var delivered: [Data] { lock.withLock { data } }
        var dropped: [CLKCoreAccessoriesDropReason] { lock.withLock { reasons } }
        /// 每次没往上交时桥说的「实际给了什么」。
        var details: [String] { lock.withLock { texts } }

        func deliver(_ chunk: Data) { lock.withLock { data.append(chunk) } }
        func drop(_ reason: CLKCoreAccessoriesDropReason, _ detail: String) {
            lock.withLock {
                reasons.append(reason)
                texts.append(detail)
            }
        }
    }

    private func callback(_ outcome: Outcome) -> CLKCoreAccessoriesDataOutHandler {
        CLKCoreAccessoriesTransport.dataOutHandler(onData: outcome.deliver, onDropped: outcome.drop)
    }

    private let connection = "0E2C1E4B-0000-4000-8000-000000000001" as NSString
    private let endpoint = "0E2C1E4B-0000-4000-8000-000000000002" as NSString

    func testTheSystemHandsOverTwoStringsAndThenTheDataAndOnlyTheDataGoesUp() {
        let outcome = Outcome()
        let handler = callback(outcome)
        XCTAssertTrue(handler(connection, endpoint, Data([0xFF, 0x5A, 0x01]) as NSData))
        XCTAssertTrue(handler(connection, endpoint, Data([0x02]) as NSData))
        XCTAssertEqual(outcome.delivered, [Data([0xFF, 0x5A, 0x01]), Data([0x02])])
        XCTAssertEqual(outcome.dropped, [])
    }

    /// 第三个位置上不是数据对象：不往上交、不崩，报一声「不是数据」。
    func testAnythingOtherThanDataInTheThirdPlaceIsDroppedNotUsed() {
        let outcome = Outcome()
        let handler = callback(outcome)
        XCTAssertTrue(handler(connection, endpoint, "不是数据" as NSString))
        XCTAssertTrue(handler(connection, endpoint, NSNumber(value: 7)))
        XCTAssertTrue(handler(connection, endpoint, nil))
        XCTAssertEqual(outcome.delivered, [])
        XCTAssertEqual(outcome.dropped, [.notData, .notData, .notData])
        // 报的是三个参数各是什么类（没给的是 nil），好知道系统实际交来了什么；值一个字都不带。
        // 类名是系统内部的（字符串、数字各有好几种），所以只认里面的「String」「Number」。
        let shapes = outcome.details.map {
            $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        }
        XCTAssertEqual(shapes.map(\.count), [3, 3, 3], "\(outcome.details)")
        guard shapes.allSatisfy({ $0.count == 3 }) else { return }
        for shape in shapes {
            XCTAssertTrue(shape[0].contains("String") && shape[1].contains("String"), "\(shape)")
        }
        XCTAssertTrue(shapes[0][2].contains("String"), "\(shapes[0])")
        XCTAssertTrue(shapes[1][2].contains("Number"), "\(shapes[1])")
        XCTAssertEqual(shapes[2][2], "nil")
        for detail in outcome.details {
            XCTAssertFalse(detail.contains("0E2C1E4B") || detail.contains("不是数据"), "带出了参数的值：\(detail)")
        }
    }

    /// 数据放在第一个位置（桥以前以为的那种调法）：第一、第二个参数不看，第三个是空的，所以什么都不交。
    func testDataInTheFirstPlaceIsNotMistakenForThePayload() {
        let outcome = Outcome()
        XCTAssertTrue(callback(outcome)(Data([1, 2, 3]) as NSData, nil, nil))
        XCTAssertEqual(outcome.delivered, [])
        XCTAssertEqual(outcome.dropped, [.notData])
    }

    func testAnEmptyChunkIsSkippedAndOneOver64KIsDropped() {
        let outcome = Outcome()
        let handler = callback(outcome)
        XCTAssertTrue(handler(connection, endpoint, NSData()))
        XCTAssertTrue(handler(connection, endpoint, Data(count: 65536) as NSData))
        XCTAssertTrue(handler(connection, endpoint, Data(count: 65537) as NSData))
        XCTAssertEqual(outcome.delivered.map(\.count), [65536])
        XCTAssertEqual(outcome.dropped, [.oversize])
        XCTAssertEqual(outcome.details, ["65537"])
    }

    /// 往上交的是一份复制：回调返回之后系统改它自己的缓冲区，交上去的那份不跟着变。
    func testWhatGoesUpIsACopy() {
        let outcome = Outcome()
        let buffer = NSMutableData(data: Data([1, 2, 3]))
        XCTAssertTrue(callback(outcome)(connection, endpoint, buffer))
        buffer.resetBytes(in: NSRange(location: 0, length: 3))
        XCTAssertEqual(outcome.delivered, [Data([1, 2, 3])])
    }

    /// 往上交的时候抛了 Objective-C 异常：在回调里接住、报一声，不让它回到系统的调用线里（那里没人接）。
    func testAnExceptionWhileHandingUpIsCaughtInsideTheCallback() {
        let outcome = Outcome()
        let handler = CLKCoreAccessoriesTransport.dataOutHandler(
            onData: { _ in _ = NSArray().object(at: 5) }, onDropped: outcome.drop)
        XCTAssertTrue(handler(connection, endpoint, Data([1]) as NSData))
        XCTAssertEqual(outcome.dropped, [.exception])
        // 只有异常的名字；它的说明文字（里面有下标、对象描述）不带出来。
        XCTAssertEqual(outcome.details, ["NSRangeException"])
    }

    func testDropCodesWrittenToDiagnosticsAreStable() {
        XCTAssertEqual(CoreAccessoriesIAP2Transport.dropCode(.notData), "not_data")
        XCTAssertEqual(CoreAccessoriesIAP2Transport.dropCode(.oversize), "oversize")
        XCTAssertEqual(CoreAccessoriesIAP2Transport.dropCode(.exception), "exception")
    }

    /// 每种原因只在头一次时记一笔：出这种事时多半每一段都会中，逐段记会把诊断刷满。
    func testEachDropReasonIsNotedOnce() {
        let traced = TraceLog()
        let transport = CoreAccessoriesIAP2Transport(trace: traced.record)
        for _ in 0..<3 { transport.droppedInbound(.notData, detail: "__NSCFString,__NSCFString,nil") }
        transport.droppedInbound(.oversize, detail: "70000")
        transport.droppedInbound(.notData, detail: "别的")
        transport.droppedInbound(.exception, detail: "NSRangeException")
        XCTAssertEqual(
            traced.lines,
            [
                "carplay.bridge.inbound_dropped args=__NSCFString,__NSCFString,nil reason=not_data",
                "carplay.bridge.inbound_dropped bytes=70000 reason=oversize",
                "carplay.bridge.inbound_dropped exception=NSRangeException reason=exception",
            ])
    }
}

private final class TraceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(topic: String, fields: [String: String])] = []

    var topics: [String] { lock.withLock { entries.map(\.topic) } }

    /// 「主题 名=值 …」，字段按名字排好。
    var lines: [String] {
        lock.withLock {
            entries.map { entry in
                ([entry.topic] + entry.fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
                    .joined(separator: " ")
            }
        }
    }

    var record: CoreAccessoriesIAP2Transport.Trace {
        { [self] topic, fields in lock.withLock { entries.append((topic, fields)) } }
    }
}
#endif
