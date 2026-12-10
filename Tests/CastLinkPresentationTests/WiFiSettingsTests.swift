import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Foundation
import XCTest

/// 详情页「车机热点」与「投屏 Wi‑Fi」行和填写表单：什么时候能存、存的是哪一组、哪里填的不对；
/// 以及全局设置页不再保留车机热点入口、各类已保存热点仍完整保留在原存储键下。
final class WiFiSettingsTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let savedWithPassword = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)

    /// 详情页按各台车机各自的键读热点（没记时「未设置」、别的车机记着的不算；打印与 `dump` 不泄露名称）；
    /// 浏览器走独立「投屏 Wi‑Fi」分组；全局设置页不再画车机热点组。
    func testDetailRowShowsEachReceiversWiFiAndSettingsHasNoGlobalWiFiSection() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let snapshot = await world.controller.snapshot
        let car = try XCTUnwrap(
            snapshot.receivers.rows.first { $0.peer.sinkID.raw == "easyconn.reverse" }?.peer)
        let key = CastPresentation.wifiKey(for: car)

        let saved = try XCTUnwrap(
            chinese.receiverWiFi(of: car, in: snapshot, savedWiFi: [key: savedWithPassword]))
        XCTAssertEqual(
            [saved.title, saved.value, saved.receiver],
            ["车机热点", "Car-AP-AB12", chinese.displayName(of: car)])
        XCTAssertEqual(saved.receiverKey, key)
        XCTAssertTrue(saved.isEditable)

        let other = try XCTUnwrap(
            chinese.receiverWiFi(
                of: car, in: snapshot, savedWiFi: ["easyconn.reverse|别的车机": savedWithPassword]))
        XCTAssertEqual(other.value, "未设置", "别的车机记着的不算")

        let english = try XCTUnwrap(
            CastPresentation(copy: .english).receiverWiFi(of: car, in: snapshot, savedWiFi: [:]))
        XCTAssertEqual([english.title, english.value], ["Car Hotspot", "Not Set"])

        // 车机浏览器也走车载界面、也要带 Wi‑Fi：它详情里不再混在「车载界面」组（`receiverWiFi` 返回 nil），
        // 而是单独成「投屏 Wi‑Fi」分组（`browserWiFiDetail`），存储键仍为 `browser.receiver|`
        let browser = DiscoveredPeer(id: "0.0.0.0:8080", name: "", sinkID: SinkID("browser.receiver"))
        XCTAssertNil(chinese.receiverWiFi(of: browser, in: snapshot, savedWiFi: [:]))
        let browserDetail = try XCTUnwrap(
            chinese.browserWiFiDetail(of: browser, in: snapshot, savedWiFi: [:]))
        XCTAssertEqual(browserDetail.receiverKey, "browser.receiver|")
        XCTAssertEqual(browserDetail.header, "投屏 Wi‑Fi")
        XCTAssertEqual(browserDetail.nameValue, "未设置")
        XCTAssertEqual(browserDetail.passwordState, .notSet)
        XCTAssertNil(browserDetail.clearTitle)

        XCTAssertFalse("\(saved)".contains("Car-AP-AB12"))
        var dumped = ""
        dump(saved, to: &dumped)
        XCTAssertFalse(dumped.contains("Car-AP-AB12"))

        // 设置页源码不再包含全局车机热点入口，也不再保留 WiFiSettingsSection 文件。
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let settingsSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"),
            encoding: .utf8)
        XCTAssertFalse(settingsSource.contains("WiFiSettingsSection"))
        XCTAssertFalse(settingsSource.contains("wifiRow("))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Sources/AppUI/Views/WiFiSettingsSection.swift").path))
    }

    /// 设置页拿掉车机热点入口后，持久层 `CarWiFiVault` 中各类已存热点（各台车机、浏览器、协议共用键）
    /// 均留在原键下完整保留、不丢失不串台，且按车机单独改/清不影响其余条目。
    func testAllSavedHotspotKindsRemainIntactInVault() throws {
        final class MemoryBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data: Data?

            var storage: CarWiFiSecretStorage {
                CarWiFiSecretStorage(
                    read: { self.lock.withLock { self.data } },
                    write: { bytes in self.lock.withLock { self.data = bytes } },
                    delete: { self.lock.withLock { self.data = nil } })
            }
        }

        let box = MemoryBox()
        let car1 = ReceiverInterfaceSize.key(sinkID: "easyconn.reverse", identity: "HU-0001")
        let car2 = ReceiverInterfaceSize.key(sinkID: "easyconn.reverse", identity: "HU-0002")
        let browser = ReceiverInterfaceSize.key(sinkID: "browser.receiver", identity: nil)
        let shared = ReceiverInterfaceSize.key(sinkID: "easyconn.reverse", identity: nil)

        let writer = CarWiFiVault(storage: box.storage)
        try writer.save(networkName: "Car-AP-1", password: "password-1", for: car1)
        try writer.save(networkName: "Car-AP-2", password: "password-2", for: car2)
        try writer.save(networkName: "Home-5G", password: "password-3", for: browser)
        try writer.save(networkName: "Shared-AP", password: "password-4", for: shared)

        // 重新打开持久化库：四份热点一份不丢、不迁错。
        let reader = CarWiFiVault(storage: box.storage)
        XCTAssertEqual(
            reader.summaries(),
            [
                car1: CarWiFiSummary(networkName: "Car-AP-1", hasPassword: true),
                car2: CarWiFiSummary(networkName: "Car-AP-2", hasPassword: true),
                browser: CarWiFiSummary(networkName: "Home-5G", hasPassword: true),
                shared: CarWiFiSummary(networkName: "Shared-AP", hasPassword: true),
            ])
        XCTAssertEqual(try reader.credentials(for: car1)?.password, "password-1")
        XCTAssertEqual(try reader.credentials(for: car2)?.password, "password-2")
        XCTAssertEqual(try reader.credentials(for: browser)?.password, "password-3")
        XCTAssertEqual(try reader.credentials(for: shared)?.password, "password-4")

        // 仅修改 car1 与清除 browser，其余车机及协议共用键均原封不动。
        try reader.save(networkName: "Car-AP-1B", password: "password-1b", for: car1)
        try reader.clear(for: browser)
        XCTAssertEqual(
            try reader.credentials(for: car1),
            CarWiFiCredentials(networkName: "Car-AP-1B", password: "password-1b"))
        XCTAssertNil(try reader.credentials(for: browser))
        XCTAssertEqual(
            try reader.credentials(for: car2),
            CarWiFiCredentials(networkName: "Car-AP-2", password: "password-2"))
        XCTAssertEqual(
            try reader.credentials(for: shared),
            CarWiFiCredentials(networkName: "Shared-AP", password: "password-4"))
    }

    /// 浏览器详情里独立的「投屏 Wi‑Fi」分组：未保存 / 无密码开放网络 / 已保存密码三种样子，
    /// 密码默认遮掩、仅点眼睛且读到明文时显示明文，离页或关闭眼睛即复原；打印与 `dump` 不泄露名称。
    func testBrowserWiFiDetailShowsStandaloneSectionWithMaskedPasswordAndClearAction() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        let browser = DiscoveredPeer(id: "0.0.0.0:8080", name: "", sinkID: SinkID("browser.receiver"))
        let car = try XCTUnwrap(
            snapshot.receivers.rows.first { $0.peer.sinkID.raw == "easyconn.reverse" }?.peer)
        let key = "browser.receiver|"

        XCTAssertNil(chinese.browserWiFiDetail(of: car, in: snapshot, savedWiFi: [:]), "车机不走浏览器分组")

        let withPassword = try XCTUnwrap(
            chinese.browserWiFiDetail(
                of: browser, in: snapshot,
                savedWiFi: [key: CarWiFiSummary(networkName: "Home-5G", hasPassword: true)]))
        XCTAssertEqual(withPassword.header, "投屏 Wi‑Fi")
        XCTAssertEqual([withPassword.nameLabel, withPassword.nameValue], ["名称", "Home-5G"])
        XCTAssertEqual(withPassword.passwordLabel, "密码")
        XCTAssertEqual(withPassword.passwordState, .saved)
        XCTAssertEqual(withPassword.maskedPasswordValue, BrowserWiFiDetail.maskedPasswordDots)
        XCTAssertEqual(withPassword.clearTitle, "清除投屏 Wi‑Fi 信息")
        XCTAssertEqual(withPassword.receiverKey, key)
        XCTAssertEqual(
            CastPresentation.displayedBrowserWiFiPassword(
                withPassword, revealed: false, loadedPassword: "s3cret-pass"),
            BrowserWiFiDetail.maskedPasswordDots, "默认遮掩")
        XCTAssertEqual(
            CastPresentation.displayedBrowserWiFiPassword(
                withPassword, revealed: true, loadedPassword: "s3cret-pass"),
            "s3cret-pass", "点眼睛后显示明文")
        XCTAssertEqual(
            CastPresentation.displayedBrowserWiFiPassword(withPassword, revealed: true, loadedPassword: nil),
            BrowserWiFiDetail.maskedPasswordDots, "读不到密码时仍保持遮掩")

        var dumped = ""
        dump(withPassword, to: &dumped)
        for text in [String(describing: withPassword), String(reflecting: withPassword), dumped] {
            XCTAssertFalse(text.contains("Home-5G"), text)
        }
        XCTAssertTrue(Mirror(reflecting: withPassword).children.isEmpty)

        let open = try XCTUnwrap(
            chinese.browserWiFiDetail(
                of: browser, in: snapshot,
                savedWiFi: [key: CarWiFiSummary(networkName: "Cafe-Free", hasPassword: false)]))
        XCTAssertEqual(open.passwordState, .openNetwork)
        XCTAssertEqual(open.maskedPasswordValue, "无")
        XCTAssertEqual(open.clearTitle, "清除投屏 Wi‑Fi 信息")
        XCTAssertEqual(
            CastPresentation.displayedBrowserWiFiPassword(open, revealed: true, loadedPassword: "ignored"),
            "无", "开放网络不显示明文密码")

        let english = try XCTUnwrap(
            CastPresentation(copy: .english).browserWiFiDetail(
                of: browser, in: snapshot,
                savedWiFi: [key: CarWiFiSummary(networkName: "Home-5G", hasPassword: true)]))
        XCTAssertEqual(english.header, "Casting Wi‑Fi")
        XCTAssertEqual([english.nameLabel, english.passwordLabel], ["Name", "Password"])
        XCTAssertEqual(english.clearTitle, "Clear Casting Wi‑Fi Details")

        snapshot.selectedSource = nil
        XCTAssertNil(chinese.browserWiFiDetail(of: browser, in: snapshot, savedWiFi: [:]), "非车载界面源不显示")
    }

    /// 右上角的按钮：从「设置车机热点」「修改车机热点」点进来的，存好就接着投，写「保存并投屏」；从详情里那一行
    /// 点进来的只是保存。
    func testTheSaveButtonSaysWhenSavingAlsoStartsCasting() {
        let form = WiFiForm(networkName: "Car-AP-AB12", password: "12345678")
        XCTAssertEqual(chinese.wifiSection(form, saved: nil, thenCasts: true).saveTitle, "保存并投屏")
        XCTAssertEqual(chinese.wifiSection(form, saved: nil).saveTitle, "保存")
        let english = CastPresentation(copy: .english)
        XCTAssertEqual(english.wifiSection(form, saved: nil, thenCasts: true).saveTitle, "Save and Cast")
        XCTAssertEqual(english.wifiSection(form, saved: nil, thenCasts: false).saveTitle, "Save")
    }

    /// 表单的标题带车名：每台各记各的，填的是哪一台要看得出。
    func testTheFormSaysWhichCarItIsFor() {
        XCTAssertEqual(chinese.wifiSection(WiFiForm(), saved: nil, receiver: "我的车").title, "“我的车”的热点")
        XCTAssertEqual(
            CastPresentation(copy: .english).wifiSection(WiFiForm(), saved: nil, receiver: "My Car").title,
            "Hotspot for “My Car”")
        XCTAssertEqual(chinese.wifiSection(WiFiForm(), saved: nil).title, "车机热点")
    }

    func testNothingSavedAndNothingTypedCannotBeSaved() {
        let section = chinese.wifiSection(WiFiForm(), saved: nil)
        XCTAssertNil(section.save)
        XCTAssertNil(section.problem)
        XCTAssertNil(section.clearTitle)
        XCTAssertEqual(section.passwordPlaceholder, "此热点的密码")
    }

    /// 没填密码照样能存成开放网络，但提醒一句：若误将有密码的车机热点留空保存成开放网络，
    /// 系统会按「无密码」去连而连不回来。
    func testANameWithoutAPasswordIsAnOpenNetwork() {
        let section = chinese.wifiSection(WiFiForm(networkName: "Car-AP-AB12"), saved: nil)
        XCTAssertEqual(section.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: ""))
        XCTAssertEqual(
            section.problem,
            "未填写密码，将按无密码网络保存。车机热点通常设有密码；密码有误时手机会断开 Wi‑Fi，投屏无法开始。")
        let typed = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "12345678"), saved: nil)
        XCTAssertNil(typed.problem)
        let english = CastPresentation(copy: .english).wifiSection(WiFiForm(networkName: "Car"), saved: nil)
        XCTAssertEqual(
            english.problem,
            "No password entered, so this is saved as an open network. A car’s hotspot usually has a password. With a wrong password the phone drops its Wi‑Fi and casting can’t start."
        )
        XCTAssertNil(chinese.wifiSection(WiFiForm(), saved: nil).problem, "名称也没填：什么都不说")
    }

    func testANameAndPasswordAreSavedTogether() {
        let section = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "12345678"), saved: nil)
        XCTAssertEqual(section.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: "12345678"))
    }

    /// 存着的密码没读出来时（见下面那一组）：打开时密码栏是空的、说「已保存」；什么都没改就没有可存的，也不会把
    /// 存着的密码当成「没有密码」存回去。
    func testOpeningSavedDetailsKeepsThePasswordWithoutShowingIt() {
        let form = WiFiForm(savedWithPassword)
        XCTAssertEqual(form, WiFiForm(networkName: "Car-AP-AB12", password: ""))
        let section = chinese.wifiSection(form, saved: savedWithPassword)
        XCTAssertNil(section.save)
        XCTAssertNil(section.problem, "密码存着，不说没填")
        XCTAssertEqual(section.passwordPlaceholder, "已保存")
        XCTAssertEqual(section.clearTitle, "清除车机热点信息")
    }

    // MARK: 存着的密码读出来放进密码栏

    /// 打开表单时密码栏带着存着的那个密码：什么都没改就没有可存的；不说没填，占位也不再是「已保存」（栏里有字）。
    func testOpeningSavedDetailsFillsInTheSavedPassword() {
        let form = WiFiForm(savedWithPassword, password: "12345678")
        XCTAssertEqual(form, WiFiForm(networkName: "Car-AP-AB12", password: "12345678"))
        let section = chinese.wifiSection(form, saved: savedWithPassword, savedPassword: "12345678")
        XCTAssertNil(section.save, "没动过：没有可存的")
        XCTAssertNil(section.problem)
        XCTAssertEqual(section.passwordPlaceholder, "此热点的密码")
        XCTAssertEqual(section.clearTitle, "清除车机热点信息")
        // 没存过的那一台：给了密码也不往空表单里填
        XCTAssertEqual(WiFiForm(nil, password: "12345678"), WiFiForm())
    }

    /// 栏里是什么就存什么：改了密码存新的；只改名称，带着栏里那个密码一起存（原来换了名称、密码栏空着会把车机
    /// 热点存成没有密码的网络）；把密码删空，就是按没有密码的网络存，照样提醒一句。
    func testWithTheSavedPasswordInTheFieldWhatIsThereIsWhatIsSaved() {
        let saved = savedWithPassword
        let changedPassword = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "abcdefgh"), saved: saved,
            savedPassword: "12345678")
        XCTAssertEqual(
            changedPassword.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: "abcdefgh"))

        let renamed = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-CD34", password: "12345678"), saved: saved,
            savedPassword: "12345678")
        XCTAssertEqual(renamed.save, WiFiSection.Save(networkName: "Car-AP-CD34", password: "12345678"))
        XCTAssertNil(renamed.problem, "密码还在栏里：不说没填")

        let emptied = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: ""), saved: saved, savedPassword: "12345678")
        XCTAssertEqual(
            emptied.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: ""), "删空了：不是「密码不动」")
        XCTAssertEqual(emptied.problem?.hasPrefix("未填写密码，将按无密码网络保存。"), true)
        XCTAssertEqual(emptied.passwordPlaceholder, "此热点的密码")
    }

    /// 存着的是没有密码的网络：读出来是空串，没动过同样没有可存的；填上密码就存。
    func testASavedOpenNetworkOpensWithAnEmptyPassword() {
        let open = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: false)
        let untouched = chinese.wifiSection(WiFiForm(open, password: ""), saved: open, savedPassword: "")
        XCTAssertNil(untouched.save)
        let typed = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "12345678"), saved: open, savedPassword: "")
        XCTAssertEqual(typed.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: "12345678"))
    }

    /// 存着的那一份这一刻读不出来（没给 `savedPassword`）：照老规矩——密码栏空着算「不动」、占位写「已保存」，
    /// 不会把存着的密码当成「没有密码」存回去。
    func testWhenTheSavedPasswordCannotBeReadAnEmptyFieldKeepsIt() {
        let form = WiFiForm(savedWithPassword, password: nil)
        XCTAssertEqual(form, WiFiForm(networkName: "Car-AP-AB12", password: ""))
        let untouched = chinese.wifiSection(form, saved: savedWithPassword, savedPassword: nil)
        XCTAssertNil(untouched.save)
        XCTAssertEqual(untouched.passwordPlaceholder, "已保存")
        let renamed = chinese.wifiSection(WiFiForm(networkName: "Car-AP-AB12 "), saved: savedWithPassword)
        XCTAssertEqual(renamed.save?.password, "", "换了名称：存着的密码不跟过去")
        let sameName = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "abcdefgh"), saved: savedWithPassword)
        XCTAssertEqual(sameName.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: "abcdefgh"))
    }

    func testANewPasswordForTheSameNetworkReplacesTheOldOne() {
        let section = chinese.wifiSection(
            WiFiForm(networkName: "Car-AP-AB12", password: "abcdefgh"), saved: savedWithPassword)
        XCTAssertEqual(section.save, WiFiSection.Save(networkName: "Car-AP-AB12", password: "abcdefgh"))
    }

    /// 换了一个网络名，存着的那个密码不跟过去：密码栏空着就是新网络没有密码。
    func testAnotherNetworkDoesNotInheritTheSavedPassword() {
        let section = chinese.wifiSection(WiFiForm(networkName: "家里"), saved: savedWithPassword)
        XCTAssertEqual(section.passwordPlaceholder, "此热点的密码")
        XCTAssertEqual(section.save, WiFiSection.Save(networkName: "家里", password: ""))
        XCTAssertEqual(section.problem?.hasPrefix("未填写密码，将按无密码网络保存。"), true, "换了名称、密码空着：提醒一句")
    }

    /// 校验和协议层 `IAP2WiFiParameters` 一样：名称最多 32 字节，密码为空或 8–63 字节，都不含 \0。
    func testWhatTheCarCannotTakeIsCaughtBeforeSaving() {
        let cases: [(WiFiForm, String)] = [
            (WiFiForm(networkName: String(repeating: "车", count: 11)), "名称过长：热点名称不超过 32 个字节。"),
            (WiFiForm(networkName: "Car-AP-AB12", password: "1234567"), "密码至少 8 位；无密码的网络请留空。"),
            (
                WiFiForm(networkName: "Car-AP-AB12", password: String(repeating: "a", count: 64)),
                "密码不超过 63 位。"
            ),
            (WiFiForm(networkName: "车机\0热点", password: "12345678"), "名称或密码中含有无法使用的字符。"),
        ]
        for (form, problem) in cases {
            let section = chinese.wifiSection(form, saved: nil)
            XCTAssertNil(section.save, "\(form)")
            XCTAssertEqual(section.problem, problem)
        }
        let longest = WiFiForm(
            networkName: String(repeating: "车", count: 10) + "ab", password: String(repeating: "a", count: 63)
        )
        XCTAssertNotNil(chinese.wifiSection(longest, saved: nil).save)
    }

    /// 系统的「智能标点」会把打的直引号换成弯引号：名称里有弯引号、长破折号时提醒一句，照样能存。
    func testCurlyQuotesInTheNameAreFlaggedButCanStillBeSaved() {
        let curly = chinese.wifiSection(
            WiFiForm(networkName: "Mia’s iPhone", password: "12345678"), saved: nil)
        XCTAssertEqual(curly.problem, "名称中含有弯引号或长破折号，请确认与「设置 › 无线局域网」中显示的完全一致。")
        XCTAssertNotNil(curly.save)
        let dash = chinese.wifiSection(WiFiForm(networkName: "Car—5G"), saved: nil)
        XCTAssertNotNil(dash.problem)
        let plain = chinese.wifiSection(
            WiFiForm(networkName: "Mia's iPhone", password: "12345678"), saved: nil)
        XCTAssertNil(plain.problem)
    }

    /// 点键盘上的联想词，系统会在后面补一个空格：名称首尾有空白时提醒一句，照样能存（名称不改）。
    func testASpaceAtEitherEndOfTheNameIsFlaggedButCanStillBeSaved() throws {
        let said = "名称的开头或末尾有空格，请确认与「设置 › 无线局域网」中显示的完全一致。"
        for name in ["Home-5G ", " Home-5G", "Home-5G\u{00A0}", "Home-5G\u{3000}", "Home-5G\t"] {
            let section = chinese.wifiSection(WiFiForm(networkName: name, password: "12345678"), saved: nil)
            XCTAssertEqual(section.problem, said, "「\(name)」")
            XCTAssertEqual(try XCTUnwrap(section.save).networkName, name, "照原样存，不替用户去掉")
        }
        // 中间的空格是名称的一部分，不提醒。
        let inside = chinese.wifiSection(WiFiForm(networkName: "Home 5G", password: "12345678"), saved: nil)
        XCTAssertNil(inside.problem)
        // 首尾空格和弯引号都有：先说空格（它看不出来）。
        let both = chinese.wifiSection(WiFiForm(networkName: "Mia’s iPhone "), saved: nil)
        XCTAssertEqual(both.problem, said)
        // 填的不对（太长）时说不对的那一句，不说空格。
        let tooLong = WiFiForm(networkName: String(repeating: "a", count: 32) + " ")
        XCTAssertEqual(chinese.wifiSection(tooLong, saved: nil).problem, "名称过长：热点名称不超过 32 个字节。")
        let english = CastPresentation(copy: .english)
        XCTAssertEqual(
            english.wifiSection(WiFiForm(networkName: "Home-5G "), saved: nil).problem,
            "The name starts or ends with a space. Make sure it matches Settings › Wi‑Fi exactly.")
    }

    func testAFailedSaveIsSaidUntilTheFormChanges() {
        let form = WiFiForm(networkName: "Car-AP-AB12", password: "12345678")
        let failed = chinese.wifiSection(form, saved: nil, saveFailed: true)
        XCTAssertEqual(failed.problem, "未能保存，请重试。")
        XCTAssertNotNil(failed.save)
    }

    /// 正在填的和要存的都不把名称、密码打出来。
    func testTypedDetailsNeverPrintTheNameOrThePassword() throws {
        // 名称用一个说明文字里不会出现的：页脚本身就写着「车机热点」
        let form = WiFiForm(networkName: "Car-AP-7291", password: "s3cret-pass")
        let save = try XCTUnwrap(chinese.wifiSection(form, saved: nil).save)
        let section = chinese.wifiSection(form, saved: nil)
        var dumped = ""
        dump(section, to: &dumped)
        for text in [
            String(describing: form), String(reflecting: form), String(describing: save),
            String(reflecting: save),
            String(describing: section), dumped,
        ] {
            XCTAssertFalse(text.contains("s3cret-pass"), text)
            XCTAssertFalse(text.contains("Car-AP-7291"), text)
        }
        XCTAssertTrue(Mirror(reflecting: form).children.isEmpty)
        XCTAssertTrue(Mirror(reflecting: save).children.isEmpty)
    }

    /// 页脚两句以内直说填哪一个：这台车机的热点、在哪里看得到，名称要一字不差。
    /// 车机热点是当前验证通过的连接路径；手机个人热点路径尚未验通，不作推荐；
    /// 不必是手机此刻连着的那个。
    func testTheFooterSaysWhichWiFiInTwoSentences() {
        let footer = chinese.wifiSection(WiFiForm(), saved: nil).footer
        for phrase in ["请填写此车机热点的名称和密码", "可在车机的热点设置中查看", "完全一致"] {
            XCTAssertTrue(footer.contains(phrase), phrase)
        }
        XCTAssertEqual(footer.filter { $0 == "。" }.count, 2, footer)
        XCTAssertFalse(footer.contains("个人热点"), footer)
        // 「手机此刻连着的」界面上现在写作「手机所连」；前两种写法界面上已经没有，留着一并防
        for phrase in ["此刻连着", "当前连接", "所连"] {
            XCTAssertFalse(footer.contains(phrase), "不必是手机此刻连着的那个：\(phrase)")
        }
        XCTAssertEqual(CastCopy.chineseSimplified.wifiShowPassword, "显示密码")
    }
}
