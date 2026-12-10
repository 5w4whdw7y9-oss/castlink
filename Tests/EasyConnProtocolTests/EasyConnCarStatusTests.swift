import EasyConnProtocol
import Foundation
import XCTest

final class EasyConnCarStatusTests: XCTestCase {
    /// 真接收端上实抓的四个取值（载荷原样，冒号后带一个空格）。
    func testTheFourMeasuredFocusChangesAreRecognised() {
        let measured: [(String, EasyConnCarStatus.AudioFocusChange)] = [
            (#"{"audioFocusChange": 4144}"#, .gained),
            (#"{"audioFocusChange": 4145}"#, .lostPermanently),
            (#"{"audioFocusChange": 4147}"#, .lostTransiently),
            (#"{"audioFocusChange": 4149}"#, .ducked),
        ]
        for (json, expected) in measured {
            XCTAssertEqual(EasyConnCarStatus.audioFocusChange(in: Data(json.utf8)), expected, json)
        }
    }

    /// 另外两个「拿到焦点」的变种取值（4146 / 4148）。
    func testTheTwoAdditionalGainVariantsAreRecognised() {
        XCTAssertEqual(
            EasyConnCarStatus.audioFocusChange(in: Data(#"{"audioFocusChange":4146}"#.utf8)),
            .gainedTransiently)
        XCTAssertEqual(
            EasyConnCarStatus.audioFocusChange(in: Data(#"{"audioFocusChange":4148}"#.utf8)),
            .gainedWithDucking)
    }

    /// 不是声音焦点的状态（实抓的蓝牙状态）、不认识的取值、坏载荷：都不当成焦点变化。
    func testOtherPayloadsAreNotFocusChanges() {
        let others = [
            #"{"bluetooth":4128}"#, #"{"audioFocusChange": 4150}"#, #"{"audioFocusChange": "4145"}"#,
            #"[4145]"#, "", "not json",
        ]
        for json in others {
            XCTAssertNil(EasyConnCarStatus.audioFocusChange(in: Data(json.utf8)), json)
        }
    }

    func testEncodedChangeReadsBack() {
        for change in EasyConnCarStatus.AudioFocusChange.allCases {
            XCTAssertEqual(EasyConnCarStatus.audioFocusChange(in: EasyConnCarStatus.encode(change)), change)
        }
    }

    // MARK: - 车机的投屏应用在前台还是后台

    /// 真接收端上实抓的两个取值（载荷原样，冒号后带一个空格）：司机切到别的界面是 4177，切回来是 4176。
    func testTheTwoMeasuredRunStatusesAreRecognised() {
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: Data(#"{"runStatus": 4177}"#.utf8)), .background)
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: Data(#"{"runStatus": 4176}"#.utf8)), .foreground)
    }

    /// 别的状态、不认识的取值、坏载荷：都不当成前后台变化；声音焦点的载荷也不是。
    func testOtherPayloadsAreNotRunStatuses() {
        let others = [
            #"{"bluetooth":4128}"#, #"{"runStatus": 4178}"#, #"{"runStatus": 4175}"#,
            #"{"runStatus": "4177"}"#,
            #"{"audioFocusChange": 4145}"#, #"[4177]"#, "", "not json",
        ]
        for json in others {
            XCTAssertNil(EasyConnCarStatus.runStatus(in: Data(json.utf8)), json)
        }
        // 反过来，前后台的载荷不是声音焦点的变化。
        XCTAssertNil(EasyConnCarStatus.audioFocusChange(in: EasyConnCarStatus.encode(.background)))
    }

    func testEncodedRunStatusReadsBack() {
        for status in EasyConnCarStatus.RunStatus.allCases {
            XCTAssertEqual(EasyConnCarStatus.runStatus(in: EasyConnCarStatus.encode(status)), status)
        }
        XCTAssertEqual(
            String(decoding: EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background), as: UTF8.self),
            #"{"runStatus":4177}"#)
    }
}
