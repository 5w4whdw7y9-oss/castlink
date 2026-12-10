import BinaryPlist
import Foundation
import XCTest

@testable import CarPlayReceiverControl

/// 主声音归谁：配件发的 `changeModes`、手机发的 `modesChanged`（见 `CarPlayModes`）。
///
/// 这里钉的是我们自己写出去、读进来的形状。真手机认不认我们发的这两条、它发来的那一条里各项的值是不是这样，
/// 没验过——形状照的是 `GET /info` 里那份初始模式的写法和三个参考实现记日志时读的键。
final class CarPlayModesTests: XCTestCase {
    private func resource(of command: BinaryPlist.Value) throws -> [String: BinaryPlist.Value] {
        guard case .dict(let fields) = command, case .dict(let params)? = fields["params"],
            case .array(let resources)? = params["resources"], resources.count == 1,
            case .dict(let resource) = resources[0]
        else {
            XCTFail("不是「params 里一项资源」的形状：\(command)")
            return [:]
        }
        XCTAssertEqual(fields["type"], .string("changeModes"))
        XCTAssertEqual(Set(fields.keys), ["type", "params"])
        XCTAssertEqual(Set(params.keys), ["resources"], "只动主声音：不带 appStates，不碰画面那一项")
        return resource
    }

    /// 拿走：主声音（2）、拿（1）、是用户发起的（500）；手机要拿回去得是用户发起的（500），借用随时（100）。
    func testTakingTheMainAudioAsksForItAsUserInitiated() throws {
        let resource = try resource(of: CarPlayModes.takeMainAudio())
        XCTAssertEqual(
            resource,
            [
                "resourceID": .integer(2), "transferType": .integer(1), "transferPriority": .integer(500),
                "takeConstraint": .integer(500), "borrowConstraint": .integer(100),
            ])
    }

    /// 放回去：主声音（2）、放回（2），别的不带。
    func testGivingTheMainAudioBackIsAnUntake() throws {
        let resource = try resource(of: CarPlayModes.untakeMainAudio())
        XCTAssertEqual(resource, ["resourceID": .integer(2), "transferType": .integer(2)])
    }

    /// 两条命令经二进制属性列表写出去再读回来还是它自己（事件通道上走的就是这种编码）。
    func testBothCommandsSurviveTheWireEncoding() throws {
        for command in [CarPlayModes.takeMainAudio(), CarPlayModes.untakeMainAudio()] {
            XCTAssertEqual(try BinaryPlist.parse(try BinaryPlist.serialize(command)), command)
        }
    }

    /// 手机说的主声音归谁：此刻在谁手上、长期归谁。认「要回去了」看长期的；没带长期那一项就看此刻的。
    func testWhoHasTheMainAudioIsReadFromModesChanged() {
        let phone = CarPlayModes.mainAudio(in: CarPlayModes.modesChanged(mainAudio: .controller))
        XCTAssertEqual(phone, CarPlayModes.MainAudio(entity: .controller, permanentEntity: .controller))
        XCTAssertEqual(phone?.owner, .controller)
        let car = CarPlayModes.mainAudio(in: CarPlayModes.modesChanged(mainAudio: .accessory))
        XCTAssertEqual(car?.owner, .accessory)
        // 语音助手、来电把主声音借走：此刻在手机手上，长期还是配件的——不算要回去了。
        let borrowed = CarPlayModes.mainAudio(
            in: CarPlayModes.modesChanged(mainAudio: .controller, permanently: .accessory))
        XCTAssertEqual(borrowed, CarPlayModes.MainAudio(entity: .controller, permanentEntity: .accessory))
        XCTAssertEqual(borrowed?.owner, .accessory)
        // 只带此刻那一项的。
        let bare: BinaryPlist.Value = .dict([
            "type": .string("modesChanged"),
            "params": .dict([
                "resources": .array([
                    .dict(["resourceID": .integer(1), "entity": .integer(1)]),
                    .dict(["resourceID": .integer(2), "entity": .integer(2)]),
                ])
            ]),
        ])
        XCTAssertEqual(
            CarPlayModes.mainAudio(in: bare), CarPlayModes.MainAudio(entity: .accessory, permanentEntity: nil)
        )
        XCTAssertEqual(CarPlayModes.mainAudio(in: bare)?.owner, .accessory)
    }

    /// 读不出主声音归谁的都是 nil：别的命令、没有资源那一栏的（假手机握手里发的那两条就是空的 `params`）、
    /// 只说画面的、不是字典的。取值不认识的那一项当没带。
    func testCommandsThatDoNotSayWhoHasTheMainAudioReadAsNothing() {
        let screenOnly: BinaryPlist.Value = .dict([
            "type": .string("modesChanged"),
            "params": .dict([
                "resources": .array([.dict(["resourceID": .integer(1), "entity": .integer(1)])])
            ]),
        ])
        let nothing: [BinaryPlist.Value] = [
            .dict(["type": .string("disableBluetooth"), "params": .dict([:])]),
            .dict(["type": .string("modesChanged"), "params": .dict([:])]),
            .dict(["type": .string("modesChanged")]),
            screenOnly, .string("modesChanged"), CarPlayModes.takeMainAudio(),
        ]
        for command in nothing { XCTAssertNil(CarPlayModes.mainAudio(in: command), "\(command)") }
        let unknown: BinaryPlist.Value = .dict([
            "type": .string("modesChanged"),
            "params": .dict([
                "resources": .array([
                    .dict(["resourceID": .integer(2), "entity": .integer(7), "permanentEntity": .string("x")])
                ])
            ]),
        ])
        XCTAssertEqual(
            CarPlayModes.mainAudio(in: unknown), CarPlayModes.MainAudio(entity: nil, permanentEntity: nil))
        XCTAssertNil(CarPlayModes.mainAudio(in: unknown)?.owner)
    }
}
