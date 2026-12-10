import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import XCTest

/// 热点表单到 `0x4301` 线上编码的全链回归：
/// 串联 `CarWiFiVault` → `WiFiForm` / `CastPresentation.wifiSection` → `CarWiFiVault.save`
/// → `CarWiFiForCast.credentials` → `IAP2WiFiParameters` → `IAP2AccessoryMessages.buildStartSession`（`0x4301`），
/// 验证原样读取不改动、删空密码发开放网络（`security=0`）、误删 1 字符行为与全链诊断零密码泄漏。
final class WiFiFormToIAP2ChainTests: XCTestCase {
    func testFormToVaultTo0x4301WireEncodingAndZeroPasswordLeakage() throws {
        let storageBox = VaultDataBox()
        let notes = ChainNotesRecorder()
        let receiverKey = "easyconn.reverse|HU-C4-92FF"
        let secretPassword = "MySecretCarPass99"
        let storage = CarWiFiSecretStorage(
            read: { storageBox.get() },
            write: { storageBox.set($0) },
            delete: { storageBox.set(nil) })
        let vault = CarWiFiVault(storage: storage, notes: notes)

        // 1. 模拟旧版已存入钥匙串的热点：升级后原样读出，什么都不改则 section.save == nil，
        // 底层存储字节零变化，投屏发出的 0x4301 仍带原密码与 security=2（WPA2）。
        try vault.save(networkName: "Car-AP", password: secretPassword, for: receiverKey)
        let bytesBeforeOpen = try XCTUnwrap(storageBox.get())

        let summary = try XCTUnwrap(vault.summaries()[receiverKey])
        let loadedPassword = try XCTUnwrap(try vault.credentials(for: receiverKey)?.password)
        XCTAssertEqual(loadedPassword, secretPassword)

        let zh = CastPresentation(copy: .chineseSimplified)
        let untouchedForm = WiFiForm(summary, password: loadedPassword)
        let untouchedSection = zh.wifiSection(
            untouchedForm, saved: summary, savedPassword: loadedPassword, receiver: "我的车")
        XCTAssertNil(untouchedSection.save, "打开表单什么都不改不得有可存项")
        XCTAssertNil(untouchedSection.problem)
        XCTAssertEqual(storageBox.get(), bytesBeforeOpen)

        let creds1 = try XCTUnwrap(
            CarWiFiForCast.credentials(for: receiverKey, in: vault, notes: notes))
        let wifi1 = try IAP2WiFiParameters(ssid: creds1.networkName, password: creds1.password)
        let msg1 = try IAP2AccessoryMessages.buildStartSession(
            address: "127.0.0.1", port: 7000, deviceID: "AA:BB:CC:DD:EE:FF", wifi: wifi1)
        let group1 = try decodeWiFiGroup(from: msg1)
        XCTAssertEqual(group1.ssid, "Car-AP")
        XCTAssertEqual(group1.password, secretPassword)
        XCTAssertEqual(group1.security, 2, "有密码的网络 0x4301 须编为 security=2（WPA2）")

        // 2. 误删 1 个字符：8 位变 7 位会被拦下并报红；9 位以上变 >=8 位无额外提示且可存。
        let eightCharSummary = CarWiFiSummary(networkName: "Car-AP", hasPassword: true)
        let sevenAfterTypo = zh.wifiSection(
            WiFiForm(networkName: "Car-AP", password: "1234567"),
            saved: eightCharSummary, savedPassword: "12345678")
        XCTAssertNil(sevenAfterTypo.save, "8 位误删成 7 位必须禁存")
        XCTAssertEqual(sevenAfterTypo.problem, "密码至少 8 位；无密码的网络请留空。")

        let nineToEight = zh.wifiSection(
            WiFiForm(networkName: "Car-AP", password: String(secretPassword.dropLast())),
            saved: summary, savedPassword: secretPassword)
        XCTAssertNotNil(nineToEight.save)
        XCTAssertNil(nineToEight.problem)

        // 3. 删空密码再保存 = 存成开放网络：页脚红字提醒，0x4301 编出空密码且 security=0（开放网络，而非 security=2）。
        let emptiedSection = zh.wifiSection(
            WiFiForm(networkName: "Car-AP", password: ""),
            saved: summary, savedPassword: loadedPassword)
        let openSave = try XCTUnwrap(emptiedSection.save)
        XCTAssertEqual(openSave.password, "")
        XCTAssertEqual(emptiedSection.problem?.hasPrefix("未填写密码，将按无密码网络保存。"), true)

        try vault.save(networkName: openSave.networkName, password: openSave.password, for: receiverKey)
        let creds2 = try XCTUnwrap(
            CarWiFiForCast.credentials(for: receiverKey, in: vault, notes: notes))
        XCTAssertEqual(creds2.password, "")
        let wifi2 = try IAP2WiFiParameters(ssid: creds2.networkName, password: creds2.password)
        let msg2 = try IAP2AccessoryMessages.buildStartSession(
            address: "127.0.0.1", port: 7000, deviceID: "AA:BB:CC:DD:EE:FF", wifi: wifi2)
        let group2 = try decodeWiFiGroup(from: msg2)
        XCTAssertEqual(group2.ssid, "Car-AP")
        XCTAssertEqual(group2.password, "")
        XCTAssertEqual(group2.security, 0, "删空密码后 0x4301 须编为开放网络 security=0，不得编成 security=2")

        // 4. 隐私红线：诊断记录与各公开类型描述/dump 绝不得含明文密码。
        for note in notes.snapshot() {
            XCTAssertFalse(note.topic.contains(secretPassword))
            for field in note.fields {
                XCTAssertFalse(field.value.contains(secretPassword), "诊断字段不得泄露密码：\(note.topic).\(field.name)")
            }
        }
        var dumped = ""
        dump(untouchedForm, to: &dumped)
        dump(creds1, to: &dumped)
        dump(openSave, to: &dumped)
        XCTAssertFalse("\(untouchedForm)\(creds1)\(openSave)\(dumped)".contains(secretPassword))
    }

    private func decodeWiFiGroup(
        from message: IAP2ControlMessage
    ) throws -> (ssid: String, password: String, channel: UInt8, security: UInt8) {
        let groupParam = try XCTUnwrap(message.parameters.first { $0.id == 1 })
        let inner = try IAP2ControlMessage.decode(
            Data([0x40, 0x40, 0x00, UInt8(6 + groupParam.value.count), 0x00, 0x00]) + groupParam.value)
        func cString(_ id: UInt16) throws -> String {
            let raw = try XCTUnwrap(inner.parameters.first { $0.id == id }?.value)
            XCTAssertEqual(raw.last, 0, "C 字符串须以 NUL 结尾")
            return try XCTUnwrap(String(data: raw.dropLast(), encoding: .utf8))
        }
        let ssid = try cString(0)
        let password = try cString(1)
        let channel = try XCTUnwrap(inner.parameters.first { $0.id == 2 }?.value.first)
        let security = try XCTUnwrap(inner.parameters.first { $0.id == 4 }?.value.first)
        return (ssid, password, channel, security)
    }
}

private final class VaultDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func get() -> Data? { lock.withLock { data } }
    func set(_ next: Data?) { lock.withLock { data = next } }
}

private final class ChainNotesRecorder: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var notes: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { notes.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { notes } }
}
