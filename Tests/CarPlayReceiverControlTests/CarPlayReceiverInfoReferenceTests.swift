import BinaryPlist
import Foundation
import XCTest

@testable import CarPlayReceiverControl

/// `GET /info` 的内容，和照参考实现的内容独立搭出来的一份逐项比。
///
/// 期望值不是用我们的 `infoPlist` 生成的：是照参考的那份能力表另搭一份（品牌字样换成我们自己的），再写成
/// 「每个顶层键一行」的文本抄进来的（`Tools/reference-vectors/info_content.py`）。文本里整数、真假、文字、
/// 字节各有各的写法，所以类型错了（比如真假写成了 0 / 1）这里也会红。
final class CarPlayReceiverInfoReferenceTests: XCTestCase {
    private func config(audio: Bool, hevc: Bool) -> CarPlayReceiverInfo.Config {
        CarPlayReceiverInfo.Config(
            name: "CastLink", deviceID: "02:43:4C:53:44:01", width: 1920, height: 1080, maxFPS: 60,
            audioEnabled: audio, hevc: hevc)
    }

    func testTheFullCapabilityListMatchesTheReferenceContent() throws {
        let lines = try Self.lines(
            of: CarPlayReceiverInfo.infoPlist(config: config(audio: true, hevc: false)))
        let expected = [
            "audioFormats = [{audioInputFormats:84,audioOutputFormats:34900,audioType:\"compatibility\",t"
                + "ype:100},{audioOutputFormats:34816,audioType:\"compatibility\",type:101},{audioInputFormats:"
                + "805306448,audioOutputFormats:805306448,audioType:\"default\",type:100},{audioOutputFormats:3"
                + "4816,audioType:\"media\",type:100},{audioOutputFormats:1073776640,audioType:\"alert\",type:1"
                + "00},{audioInputFormats:1879048528,audioOutputFormats:1879048528,audioType:\"telephony\",type"
                + ":100},{audioInputFormats:536870976,audioOutputFormats:536870976,audioType:\"speechRecognitio"
                + "n\",type:100},{audioOutputFormats:1073776640,audioType:\"default\",type:101},{audioOutputFor"
                + "mats:12582912,audioType:\"media\",type:102}]",
            "audioLatencies = [{audioType:\"compatibility\",inputLatencyMicros:0,outputLatencyMicros:5000"
                + "0,type:100},{audioType:\"compatibility\",inputLatencyMicros:0,outputLatencyMicros:50000,type"
                + ":101},{audioType:\"default\",inputLatencyMicros:0,outputLatencyMicros:50000,type:100},{audio"
                + "Type:\"media\",inputLatencyMicros:0,outputLatencyMicros:50000,type:100},{audioType:\"alert\""
                + ",inputLatencyMicros:0,outputLatencyMicros:50000,type:100},{audioType:\"telephony\",inputLate"
                + "ncyMicros:0,outputLatencyMicros:50000,type:100},{audioType:\"speechRecognition\",inputLatenc"
                + "yMicros:0,outputLatencyMicros:50000,type:100},{audioType:\"default\",inputLatencyMicros:0,ou"
                + "tputLatencyMicros:50000,type:101},{audioType:\"media\",inputLatencyMicros:0,outputLatencyMic"
                + "ros:200000,type:102},{audioType:\"default\",inputLatencyMicros:0,outputLatencyMicros:200000,"
                + "type:102},{inputLatencyMicros:0,outputLatencyMicros:50000,type:100},{inputLatencyMicros:0,ou"
                + "tputLatencyMicros:50000,type:101},{inputLatencyMicros:0,outputLatencyMicros:200000,type:102}"
                + "]",
            "bluetoothIDs = [\"02:43:4C:53:44:01\"]",
            "deviceID = \"02:43:4C:53:44:01\"",
            "displays = [{features:10,heightPhysical:113,heightPixels:1080,initialViewArea:0,mapAppearanc"
                + "eMode:0,mapAppearanceSetting:0,maxFPS:60,primaryInputDevice:1,type:110,uiAppearanceMode:0,ui"
                + "AppearanceSetting:0,uuid:\"b7e6c5a0-1111-4000-8000-000000000001\",viewAreas:[{heightPixels:1"
                + "080,originXPixels:0,originYPixels:0,safeArea:{drawUIOutsideSafeArea:true,heightPixels:1080,o"
                + "riginXPixels:0,originYPixels:0,widthPixels:1920},widthPixels:1920}],widthPhysical:200,widthP"
                + "ixels:1920}]",
            "extendedFeatures = [\"vocoderInfo\",\"enhancedRequestCarUI\"]",
            "features = 418060152546",
            "hidDevices = [{displayUUID:\"b7e6c5a0-1111-4000-8000-000000000001\",hidCountryCode:0,hid"
                + "Descriptor:<050d0904a101050d0922a1020938150025017508950181021500250109337501950181029507"
                + "81030501268007093075109501810226380409318102c0050d0922a102093815002501750895018102150025"
                + "010933750195018102950781030501268007093075109501810226380409318102c0c0>,hidProductID:1,h"
                + "idVendorID:2,name:\"CastLink 触控屏\",uuid:\"2a2a2a2a\"},{displayUUID:\"b7e6c5a0-1111-40"
                + "00-8000-000000000001\",hidCountryCode:0,hidDescriptor:<05010908a101050909011500250175019"
                + "5018102050c0a23020a2402950281029505810105010901a100093009311581257f750895028102c00938158"
                + "1257f750895018106c0>,hidProductID:1,hidVendorID:2,name:\"CastLink 旋钮\",uuid:\"2a2a2a2b"
                + "\"},{displayUUID:\"b7e6c5a0-1111-4000-8000-000000000001\",hidCountryCode:0,hidDescriptor"
                + ":<050c0901a10115002506050c0a00000ab0000ab1000acd000ab5000ab6000a9e02750895018100c0>,hidP"
                + "roductID:1,hidVendorID:2,name:\"CastLink 多媒体键\",uuid:\"2a2a2a2c\"},{displayUUID:\"b7"
                + "e6c5a0-1111-4000-8000-000000000001\",hidCountryCode:0,hidDescriptor:<050b0907a1011500251"
                + "1050b0900092009210926092f09b009b109b209b309b409b509b609b709b809b909ba09bb0507092a7508950"
                + "18100c0>,hidProductID:1,hidVendorID:2,name:\"CastLink 电话键\",uuid:\"2a2a2a2d\"}]",
            "keepAliveLowPower = false",
            "keepAliveSendStatsAsBody = false",
            "manufacturer = \"CastLink\"",
            "model = \"CastLink1,1\"",
            "modes = {appStates:[{appStateID:2,state:false},{appStateID:1,speechMode:-1},{appStateID:3,st"
                + "ate:false}],resources:[{borrowConstraint:100,resourceID:1,takeConstraint:100,transferPriorit"
                + "y:100,transferType:1,unborrowConstraint:100},{borrowConstraint:100,resourceID:2,takeConstrai"
                + "nt:100,transferPriority:100,transferType:1,unborrowConstraint:100}]}",
            "name = \"CastLink\"",
            "rightHandDrive = false",
            "sourceVersion = \"509.11\"",
            "statusFlags = 4",
        ]
        XCTAssertEqual(lines.count, expected.count, "顶层键的个数")
        for (mine, theirs) in zip(lines, expected) {
            XCTAssertEqual(mine, theirs)
        }
    }

    func testWithoutSoundAndWithHEVCOnlyTheseKeysChange() throws {
        let full = try Self.lines(of: CarPlayReceiverInfo.infoPlist(config: config(audio: true, hevc: false)))
        let lines = try Self.lines(
            of: CarPlayReceiverInfo.infoPlist(config: config(audio: false, hevc: true)))
        let changed = Set(lines).symmetricDifference(Set(full)).map {
            String($0.prefix(while: { $0 != " " }))
        }
        XCTAssertEqual(
            Set(changed), ["audioFormats", "audioLatencies", "features", "hevcInfo", "modes"],
            "和带声音、H.264 的那一份相比，只有这几个键不同")
        let expected = [
            "features = 417987798242",
            "hevcInfo = {}",
            "modes = {appStates:[{appStateID:2,state:false},{appStateID:1,speechMode:-1},{appStateID:3,st"
                + "ate:false}],resources:[{borrowConstraint:100,resourceID:1,takeConstraint:100,transferPriorit"
                + "y:100,transferType:1,unborrowConstraint:100}]}",
        ]
        for line in expected { XCTAssertTrue(lines.contains(line), line) }
        XCTAssertFalse(lines.contains { $0.hasPrefix("audioFormats") || $0.hasPrefix("audioLatencies") })
    }

    // MARK: 写成文本

    /// 每个顶层键一行 `键 = 值`，按键排序。
    private static func lines(of value: BinaryPlist.Value) throws -> [String] {
        // 先编成二进制 plist 再解回来：比的是线上那份，不是内存里的值。
        guard case .dict(let fields) = try BinaryPlist.parse(try BinaryPlist.serialize(value)) else {
            XCTFail("顶层不是字典")
            return []
        }
        return fields.keys.sorted().map { "\($0) = \(text(fields[$0]!))" }
    }

    /// 整数写十进制，真假写 `true` / `false`，文字带引号，字节写成 `<十六进制>`，字典按键排序。
    ///
    /// 只认这份能力表里会出现的五种；别的种类写成一句认得出来的话，和期望的文本一定对不上。
    /// 不用穷举的 `switch`：值的种类以后添了新的，这里不该跟着编不过。
    private static func text(_ value: BinaryPlist.Value) -> String {
        if case .bool(let flag) = value { return flag ? "true" : "false" }
        if case .integer(let number) = value { return String(number) }
        if case .string(let string) = value {
            return "\""
                + string.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        if case .data(let data) = value {
            return "<" + data.map { ($0 < 0x10 ? "0" : "") + String($0, radix: 16) }.joined() + ">"
        }
        if case .array(let items) = value { return "[" + items.map(text).joined(separator: ",") + "]" }
        if case .dict(let fields) = value {
            return "{" + fields.keys.sorted().map { "\($0):\(text(fields[$0]!))" }.joined(separator: ",")
                + "}"
        }
        return "<能力表里不该有的种类>"
    }
}
