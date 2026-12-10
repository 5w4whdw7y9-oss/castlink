import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 存下来的那一份 `CarWiFiStore`。约定和内存里的那一份（`CarWiFiStoreTests`）一样，另外钉住：存的是一整块、
/// 不合规则的不存、存储出错时不猜、错误里不带用户填的内容、从只有一份的时候怎么搬过来。存储用内存里的假的。
final class CarWiFiVaultTests: XCTestCase {
    private let car = "easyconn.reverse|HU-0001"
    private let bench = "easyconn.reverse|HU-0002"
    private let browser = "browser.receiver|"

    func testWhatIsSavedComesBackAndTheSummaryOnlySaysWhetherThereIsAPassword() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        XCTAssertEqual(vault.summaries(), [:])
        XCTAssertNil(try vault.credentials(for: car))

        try vault.save(networkName: "车机热点", password: "12345678", for: car)

        XCTAssertEqual(vault.summaries(), [car: CarWiFiSummary(networkName: "车机热点", hasPassword: true)])
        XCTAssertEqual(
            try vault.credentials(for: car), CarWiFiCredentials(networkName: "车机热点", password: "12345678"))
        XCTAssertEqual(shelf.writes, 1, "名称和密码存成一项")
    }

    /// 每台各记各的，都在同一项里；这一台没记过就是没有。
    func testEachReceiverHasItsOwnInTheSameItemAndAnotherOnesIsNeverUsed() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try vault.save(networkName: "家里", password: "home-pass-1", for: bench)
        XCTAssertNil(try vault.credentials(for: car), "车上那台没记过：不拿测试台的去试")

        try vault.save(networkName: "车机热点", password: "car-pass-12", for: car)
        XCTAssertEqual(
            try vault.credentials(for: car), CarWiFiCredentials(networkName: "车机热点", password: "car-pass-12"))
        XCTAssertEqual(
            try vault.credentials(for: bench), CarWiFiCredentials(networkName: "家里", password: "home-pass-1"))
        XCTAssertEqual(
            vault.summaries(),
            [
                car: CarWiFiSummary(networkName: "车机热点", hasPassword: true),
                bench: CarWiFiSummary(networkName: "家里", hasPassword: true),
            ])

        // 「密码不动」只看这一台自己的。
        try vault.save(networkName: "车机热点", password: nil, for: browser)
        XCTAssertEqual(try vault.credentials(for: browser)?.password, "", "不去拿别的接收端的密码")
    }

    func testANilPasswordKeepsTheSavedOneAndAnEmptyOneRemovesIt() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        try vault.save(networkName: "home", password: "12345678", for: car)

        try vault.save(networkName: "home-5G", password: nil, for: car)
        XCTAssertEqual(
            try vault.credentials(for: car), CarWiFiCredentials(networkName: "home-5G", password: "12345678"))

        try vault.save(networkName: "home-5G", password: "", for: car)
        XCTAssertEqual(vault.summaries(), [car: CarWiFiSummary(networkName: "home-5G", hasPassword: false)])
        XCTAssertEqual(try vault.credentials(for: car)?.password, "")
    }

    func testANilPasswordWithNothingSavedMeansAnOpenNetwork() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        try vault.save(networkName: "open", password: nil, for: car)
        XCTAssertEqual(try vault.credentials(for: car), CarWiFiCredentials(networkName: "open", password: ""))
    }

    /// 忘掉一台的，别的还在；都没有了，存着的那一项删掉（不是写成空的）。
    func testClearingForgetsThatReceiverOnlyAndTheItemGoesWhenNothingIsLeft() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try vault.save(networkName: "home", password: "12345678", for: bench)
        try vault.save(networkName: "car", password: "87654321", for: car)

        try vault.clear(for: bench)
        XCTAssertNil(try vault.credentials(for: bench))
        XCTAssertEqual(try vault.credentials(for: car)?.networkName, "car", "别的接收端的不动")
        XCTAssertNotNil(shelf.item)

        try vault.clear(for: car)
        XCTAssertEqual(vault.summaries(), [:])
        XCTAssertNil(shelf.item, "都没有了：存着的那一项删掉了，不是写成空的")
        let writes = shelf.writes
        XCTAssertNoThrow(try vault.clear(for: car), "本来就没有也算成功")
        XCTAssertEqual(shelf.writes, writes, "没有的不用写")

        try vault.save(networkName: "home", password: "12345678", for: bench)
        try vault.save(networkName: "car", password: "87654321", for: car)
        try vault.clearAll()
        XCTAssertNil(shelf.item, "全部忘掉")
        XCTAssertNoThrow(try vault.clearAll())
    }

    /// 「扫描整个网段」找到的车机没有身份、认不出是哪一台：它那一把键下面不存热点（存了就会被下一台扫描到的拿去
    /// 用），同一种协议里别的没有身份的接收端存的也查不到它头上。不存的那一下记一笔，不一声不吭。
    /// 新的连接流程里「名下存着热点」的口径只有一句（`countsAsOnRecord`）：带着密码才算。只存了名称的那一份，
    /// 控制器照「没存」办（不带出去、每次点了都去蓝牙要），界面拿到的摘要说的也是不算——首页那个「填写热点
    /// 名称和密码」不能因为名下有这一条就拿掉。
    func testARecordWithoutAPasswordDoesNotCountAsOnRecordAnywhere() throws {
        let vault = CarWiFiVault(storage: Shelf().storage, notes: RecordingNotes())
        let sink = SinkID("easyconn.reverse")
        let named = DiscoveredPeer(id: "192.168.43.1:10930", name: "只有名称", sinkID: sink, identity: "HU-NAME")
        let whole = DiscoveredPeer(
            id: "192.168.43.2:10930", name: "名称和密码", sinkID: sink, identity: "HU-WHOLE")
        try vault.save(networkName: "Car-AP", password: "", for: ReceiverInterfaceSize.key(for: named))
        try vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: whole))
        let flow = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: nil)
        )
        for (peer, counts) in [(named, false), (whole, true)] {
            let key = ReceiverInterfaceSize.key(for: peer)
            let credentials = try XCTUnwrap(try vault.credentials(for: key), peer.name)
            let summary = try XCTUnwrap(vault.summaries()[key], peer.name)
            XCTAssertEqual(credentials.countsAsOnRecord, counts, peer.name)
            XCTAssertEqual(summary.countsAsOnRecord, counts, "界面拿到的摘要和控制器说的一样（\(peer.name)）")
            XCTAssertEqual(flow.hasSavedHotspot(peer), counts, peer.name)
            XCTAssertEqual(flow.savedHotspot(peer) != nil, counts, peer.name)
        }
    }

    func testNothingIsSavedUnderTheKeyOfACarFoundByScanningAndItNeverGetsAnotherOnes() throws {
        let notes = RecordingNotes()
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage, notes: notes)
        let sink = SinkID("easyconn.reverse")
        let scanned = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "车机（192.168.43.1）", sinkID: sink, origin: .probed)
        let typed = DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: sink)
        let shared = ReceiverInterfaceSize.key(for: typed)
        let own = ReceiverInterfaceSize.key(for: scanned)
        try vault.save(networkName: "Car-AP", password: "car-pass-12", for: shared)
        let writes = shelf.writes

        XCTAssertNil(try vault.credentials(for: own), "手填地址的那一台存的不拿给它")
        try vault.save(networkName: "Other-AP", password: "other-pass-1", for: own)
        XCTAssertNil(try vault.credentials(for: own), "往它名下存：不存")
        XCTAssertEqual(shelf.writes, writes, "存储没被写过")
        XCTAssertEqual(vault.summaries(), [shared: CarWiFiSummary(networkName: "Car-AP", hasPassword: true)])
        let said = notes.notes(about: "receiver.not_kept").map {
            $0.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(said, ["what=wifi why=scanned"])
        XCTAssertEqual(notes.notes(about: "carwifi.saved").count, 1, "只有手填地址的那一回算存了")

        // 新的连接流程问「这一台名下存没存着热点」：扫描到的这一台没有，手填地址的那一台有。
        let flow = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: nil)
        )
        XCTAssertEqual(flow.hasSavedHotspot(scanned), false)
        XCTAssertNil(flow.savedHotspot(scanned))
        XCTAssertEqual(flow.hasSavedHotspot(typed), true)
        // 造内容源时照键去查的那一下（`SourceRequest.receiverKey`）也一样。
        XCTAssertNil(CarWiFiForCast.credentials(for: own, in: vault, forThisCast: nil, notes: notes))
        XCTAssertNotNil(CarWiFiForCast.credentials(for: shared, in: vault, forThisCast: nil, notes: notes))
    }

    /// 清除留一笔 `carwifi.cleared scope=one|all`：只有这一个词，不带名称、密码、是哪一台。这一台本来就没存着的
    /// 不记。（清除原来不留记录：「上一遍还存着、下一遍没存着」读记录的人看不出是被清掉了。）
    func testClearingLeavesANoteThatDoesNotSayWhichReceiver() throws {
        let notes = RecordingNotes()
        let vault = CarWiFiVault(storage: Shelf().storage, notes: notes)
        func cleared() -> [String] {
            notes.notes(about: "carwifi.cleared").map {
                $0.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        try vault.save(networkName: "home", password: "12345678", for: bench)
        try vault.save(networkName: "car", password: "87654321", for: car)
        XCTAssertEqual(cleared(), [])

        try vault.clear(for: car)
        XCTAssertEqual(cleared(), ["scope=one"], "别的车机的还在：改写那一项，也记")
        try vault.clear(for: car)
        XCTAssertEqual(cleared(), ["scope=one"], "本来就没存着：不记")
        try vault.clear(for: bench)
        XCTAssertEqual(cleared(), ["scope=one", "scope=one"], "最后一台：那一项删掉，也记")
        try vault.clearAll()
        XCTAssertEqual(cleared(), ["scope=one", "scope=one", "scope=all"])
        let said = notes.notes(about: "carwifi.cleared").flatMap { $0.fields.map(\.value) }.joined()
        for secret in ["home", "car", "12345678", "87654321", "HU-0001", "HU-0002"] {
            XCTAssertFalse(said.contains(secret), secret)
        }
    }

    func testTheNextLaunchReadsWhatThisOneSaved() throws {
        let shelf = Shelf()
        try CarWiFiVault(storage: shelf.storage).save(
            networkName: "home", password: "correct horse", for: car)

        let relaunched = CarWiFiVault(storage: shelf.storage)

        XCTAssertEqual(
            try relaunched.credentials(for: car),
            CarWiFiCredentials(networkName: "home", password: "correct horse"))
    }

    /// 手机是按字节比网络名的：不替用户去空格、改大小写。
    func testTheNameIsKeptExactlyAsTyped() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        try vault.save(networkName: " My WiFi ", password: " pass word ", for: car)
        XCTAssertEqual(
            try vault.credentials(for: car),
            CarWiFiCredentials(networkName: " My WiFi ", password: " pass word "))
    }

    /// 最近存的排前面，最多留 `maxReceivers` 台：多了的忘掉最久没动的那一台；重新存过的算刚动过。
    func testOnlyTheMostRecentlySavedReceiversAreKept() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        XCTAssertEqual(CarWiFiVault.maxReceivers, RememberedCars.limit, "和用过的车机一样多")
        for index in 0..<CarWiFiVault.maxReceivers {
            try vault.save(networkName: "net-\(index)", password: "", for: "sink|\(index)")
        }
        try vault.save(networkName: "net-0", password: "", for: "sink|0")
        try vault.save(networkName: "newest", password: "", for: "sink|new")

        let kept = vault.summaries()
        XCTAssertEqual(kept.count, CarWiFiVault.maxReceivers)
        XCTAssertNil(kept["sink|1"], "最久没动的那一台忘掉了")
        XCTAssertNotNil(kept["sink|0"], "重新存过的算刚动过")
        XCTAssertNotNil(kept["sink|new"])
    }

    /// 存成的那一下记一笔 `carwifi.saved`（只有有没有密码，不带名称、密码或哪一台）；读不记。
    func testSavingIsNotedWithSecuredFlagOnly() throws {
        let notes = RecordingNotes()
        let vault = CarWiFiVault(storage: Shelf().storage, notes: notes)
        try vault.save(networkName: "home-network", password: "s3cret-pass", for: bench)
        try vault.save(networkName: "car", password: "", for: car)
        _ = vault.summaries()
        XCTAssertEqual(
            notes.notes.map { "\($0.topic) " + $0.fields.map { "\($0.name)=\($0.value)" }.joined() },
            ["carwifi.saved secured=1", "carwifi.saved secured=0"])
        for note in notes.notes {
            let text = note.fields.map(\.value).joined(separator: " ")
            for secret in ["home-network", "s3cret-pass", bench, car] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
    }

    // MARK: 投屏那一刻按这一台读

    /// 「不带凭据、只请手机来连」的那一次试投：控制器在请求里说了才算；记一笔
    /// `status=probe`，不查存着的。蓝牙里车机刚给了一组的、调试参数给了覆盖值的不试投——那两样是真的，照平常带。
    func testAProbeIsOnlyWhenTheRequestSaysSoAndNothingRealWasGiven() {
        let notes = RecordingNotes()
        let given = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")
        var statuses: [String] { notes.notes(about: "carplay.wifi_credentials").compactMap { $0["status"] } }

        XCTAssertFalse(CarWiFiForCast.probes(SourceRequest(receiverKey: car), notes: notes), "平常的不试投")
        XCTAssertEqual(statuses, [], "不试投的这里不记：那一笔由 `credentials` 记")
        let probing = SourceRequest(receiverKey: car, probesWithoutCredentials: true)
        XCTAssertTrue(CarWiFiForCast.probes(probing, notes: notes))
        XCTAssertEqual(statuses, ["probe"])
        let withGiven = SourceRequest(
            receiverKey: car, wifiForThisCast: given, probesWithoutCredentials: true)
        XCTAssertFalse(CarWiFiForCast.probes(withGiven, notes: notes), "蓝牙里车机刚给了一组：用它")
        XCTAssertFalse(
            CarWiFiForCast.probes(probing, override: given, notes: notes), "调试参数给了覆盖值：用它")
        XCTAssertEqual(statuses, ["probe"], "那两种这里也不记")
    }

    /// 造内容源的那一刻读这一次带的 Wi‑Fi：这一台存着的就是它；没存过就不带（别的接收端存着也不拿）；调试参数
    /// 给了覆盖值就用覆盖值、不读存着的；钥匙串读不出来按没存过走。每次记一笔，只有一个状态词。
    func testTheLookupForACastUsesThisReceiversOwnAndNotesOnlyAStatusWord() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try vault.save(networkName: "home-network", password: "s3cret-pass", for: bench)
        let notes = RecordingNotes()
        let home = CarWiFiCredentials(networkName: "home-network", password: "s3cret-pass")
        let fromArguments = CarWiFiCredentials(networkName: "bench-ap", password: "another-pass")

        XCTAssertEqual(CarWiFiForCast.credentials(for: bench, in: vault, notes: notes), home)
        XCTAssertNil(CarWiFiForCast.credentials(for: car, in: vault, notes: notes), "这一台没存过：不拿测试台的")
        XCTAssertEqual(
            CarWiFiForCast.credentials(for: car, in: vault, override: fromArguments, notes: notes),
            fromArguments)
        XCTAssertEqual(
            CarWiFiForCast.credentials(for: bench, in: vault, override: fromArguments, notes: notes),
            fromArguments,
            "给了覆盖值：这一台存着的也不读")
        XCTAssertEqual(
            CarWiFiForCast.credentials(for: car, in: nil, override: fromArguments, notes: notes),
            fromArguments,
            "没有金库也用得了覆盖值")
        // 蓝牙里车机刚给的、只给这一次投屏的那一组：排在最前，调试参数给的、这一台存着的都不读。
        let fromTheCar = CarWiFiCredentials(networkName: "car-ap", password: "from-bluetooth")
        XCTAssertEqual(
            CarWiFiForCast.credentials(
                for: bench, in: vault, forThisCast: fromTheCar, override: fromArguments, notes: notes),
            fromTheCar)
        XCTAssertEqual(
            CarWiFiForCast.credentials(for: car, in: nil, forThisCast: fromTheCar, notes: notes), fromTheCar,
            "没有金库也用得了")
        shelf.failing = .read
        XCTAssertNil(CarWiFiForCast.credentials(for: bench, in: vault, notes: notes), "读不出来：按没存过走")
        XCTAssertNil(CarWiFiForCast.credentials(for: bench, in: nil, notes: notes))

        let said = notes.notes(about: "carplay.wifi_credentials")
        XCTAssertEqual(
            said.map { $0["status"] },
            ["saved", "none", "override", "override", "override", "bluetooth", "bluetooth", "unreadable"],
            "没有金库也没有那两样给的那一次不记")
        XCTAssertEqual(notes.notes.count, said.count, "别的都不记")
        for note in said {
            XCTAssertEqual(note.fields.map(\.name), ["status"], "只有一个状态词：不带键、名称和密码")
        }
    }

    // MARK: 规则（和协议层 `IAP2WiFiParameters` 一样）

    func testNamesAndPasswordsAtTheEdgesOfTheRules() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        let longestName = String(repeating: "n", count: 32)
        let tenHanAndTwo = String(repeating: "车", count: 10) + "ab"
        for name in ["a", longestName, tenHanAndTwo] {
            XCTAssertNoThrow(
                try vault.save(networkName: name, password: "", for: car), "名称 \(name.utf8.count) 字节")
        }
        for password in ["", "12345678", String(repeating: "p", count: 63), "密码密码密"] {
            XCTAssertNoThrow(
                try vault.save(networkName: "home", password: password, for: car),
                "密码 \(password.utf8.count) 字节")
        }
    }

    func testWhatBreaksTheRulesIsRefusedAndNothingIsWritten() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try vault.save(networkName: "home", password: "12345678", for: car)
        let before = shelf.item

        let badNames = ["", String(repeating: "n", count: 33), String(repeating: "车", count: 11), "ho\0me"]
        for name in badNames {
            XCTAssertThrowsError(try vault.save(networkName: name, password: "12345678", for: car)) { error in
                XCTAssertEqual(error as? CarWiFiVaultError, .invalidNetworkName, "名称 \(name.utf8.count) 字节")
            }
        }
        let badPasswords = ["1", "1234567", String(repeating: "p", count: 64), "1234\05678", "密码"]
        for password in badPasswords {
            XCTAssertThrowsError(try vault.save(networkName: "home", password: password, for: car)) { error in
                XCTAssertEqual(error as? CarWiFiVaultError, .invalidPassword, "密码 \(password.utf8.count) 字节")
            }
        }
        for receiver in ["", String(repeating: "r", count: 257)] {
            XCTAssertThrowsError(try vault.save(networkName: "home", password: "12345678", for: receiver)) {
                XCTAssertEqual($0 as? CarWiFiVaultError, .invalidReceiver)
            }
        }

        XCTAssertEqual(shelf.writes, 1)
        XCTAssertEqual(shelf.item, before, "原来存着的没动")
    }

    func testTheErrorsCarryNothingTheUserTyped() {
        let vault = CarWiFiVault(storage: Shelf().storage)
        let secretName = String(repeating: "家里的网络名", count: 3)
        XCTAssertThrowsError(try vault.save(networkName: secretName, password: "hunter2", for: car)) {
            error in
            for text in [
                "\(error)", String(reflecting: error), ErrorDigest.of(error), error.localizedDescription,
            ] {
                XCTAssertFalse(text.contains("家里"), text)
                XCTAssertFalse(text.contains("hunter2"), text)
            }
        }
        XCTAssertThrowsError(try vault.save(networkName: "home", password: "hunter2", for: car)) { error in
            for text in [
                "\(error)", String(reflecting: error), ErrorDigest.of(error), error.localizedDescription,
            ] {
                XCTAssertFalse(text.contains("hunter2"), text)
            }
        }
    }

    // MARK: 存储那一头出错

    func testAReadFailureIsNotMistakenForNothingSaved() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try vault.save(networkName: "home", password: "12345678", for: car)
        let before = shelf.item
        shelf.failing = .read

        XCTAssertThrowsError(try vault.credentials(for: car)) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        XCTAssertEqual(vault.summaries(), [:])
        XCTAssertThrowsError(
            try vault.save(networkName: "other", password: nil, for: car), "密码不动，可是读不出来：不猜"
        ) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        // 给了密码也不能存：别的接收端的那几份读不出来，一存就把它们盖掉了。
        XCTAssertThrowsError(try vault.save(networkName: "other", password: "12345678", for: bench)) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        XCTAssertThrowsError(try vault.clear(for: car)) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        XCTAssertEqual(shelf.item, before)
        XCTAssertEqual(shelf.writes, 1)
    }

    func testWriteAndDeleteFailuresComeBackAsTheyAre() throws {
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        shelf.failing = .write
        XCTAssertThrowsError(try vault.save(networkName: "home", password: "12345678", for: car)) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        XCTAssertEqual(vault.summaries(), [:])

        shelf.failing = nil
        try vault.save(networkName: "home", password: "12345678", for: car)
        shelf.failing = .delete
        XCTAssertThrowsError(try vault.clear(for: car)) {
            XCTAssertEqual($0 as? Shelf.Failure, .status(-25308))
        }
        XCTAssertThrowsError(try vault.clearAll()) { XCTAssertEqual($0 as? Shelf.Failure, .status(-25308)) }
        XCTAssertEqual(
            vault.summaries(), [car: CarWiFiSummary(networkName: "home", hasPassword: true)], "没删掉就还在")
    }

    /// 存着的不是这里写的样子（别的版本写的、坏了的、不合规则的）：读不出来，但带上密码重新存、或者清除都行。
    func testARecordThisVersionDidNotWriteIsUnreadableButCanBeReplacedOrCleared() throws {
        let strange: [Data] = [
            Data(), Data([0x00, 0xFF, 0x7B]), Data(#"{"version":1}"#.utf8), Data(#"{"version":2}"#.utf8),
            Data(#"{"networkName":"home","password":"12345678","version":1}"#.utf8),
            Data(#"{"networkName":"home","password":"12345678","version":2}"#.utf8),
            Data(#"{"networkName":"home","password":"12345678","version":3}"#.utf8),
            Data(#"{"receivers":[],"version":3}"#.utf8),
            Data(#"{"networkName":"","password":"12345678","version":1}"#.utf8),
            Data(#"{"networkName":"home","password":"short","version":1}"#.utf8),
            Data(
                #"{"receivers":[{"networkName":"home","password":"short","receiver":"a|b"}],"version":2}"#
                    .utf8),
            Data(#"{"receivers":[{"networkName":"home","password":"","receiver":""}],"version":2}"#.utf8),
        ]
        for data in strange {
            let shelf = Shelf()
            shelf.item = data
            let vault = CarWiFiVault(storage: shelf.storage)
            let what = String(decoding: data, as: UTF8.self)

            XCTAssertThrowsError(try vault.credentials(for: car), what) {
                XCTAssertEqual($0 as? CarWiFiVaultError, .unreadableRecord)
            }
            XCTAssertEqual(vault.summaries(), [:])
            XCTAssertThrowsError(try vault.save(networkName: "home", password: nil, for: car)) {
                XCTAssertEqual($0 as? CarWiFiVaultError, .unreadableRecord)
            }
            XCTAssertEqual(shelf.item, data, "不动的时候什么也不改")

            try vault.save(networkName: "home", password: "12345678", for: car)
            XCTAssertEqual(
                try vault.credentials(for: car), CarWiFiCredentials(networkName: "home", password: "12345678")
            )

            shelf.item = data
            try vault.clear(for: car)
            XCTAssertNil(shelf.item, "读不出来的：清除就是整项删掉")
            XCTAssertNil(try vault.credentials(for: car))
        }
    }

    func testSavesFromManyThreadsLeaveOneWholeRecord() throws {
        let vault = CarWiFiVault(storage: Shelf().storage)
        let names = (0..<8).map { "net-\($0)" }
        let receivers = ["a|1", "b|2", "c|3"]
        DispatchQueue.concurrentPerform(iterations: 200) { round in
            let name = names[round % names.count]
            try? vault.save(networkName: name, password: "password-\(name)", for: receivers[round % 3])
            _ = vault.summaries()
        }
        for receiver in receivers {
            let saved = try XCTUnwrap(try vault.credentials(for: receiver))
            XCTAssertTrue(names.contains(saved.networkName))
            XCTAssertEqual(saved.password, "password-\(saved.networkName)", "名称和密码是同一次存的")
        }
        XCTAssertEqual(vault.summaries().count, 3, "三台各一份，谁也没把谁盖掉")
    }
}

/// 数被问了几次。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// 内存里的假存储：一项，数得出写了几次，可以让某一种操作失败。
private final class Shelf: @unchecked Sendable {
    enum Failure: Error, Equatable { case status(Int32) }
    enum Operation { case read, write, delete }

    private let lock = NSLock()
    private var stored: Data?
    private var written = 0
    private var broken: Operation?

    var item: Data? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    var writes: Int { lock.withLock { written } }
    var failing: Operation? {
        get { lock.withLock { broken } }
        set { lock.withLock { broken = newValue } }
    }

    var storage: CarWiFiSecretStorage {
        CarWiFiSecretStorage(
            read: { [self] in
                try lock.withLock {
                    if broken == .read { throw Failure.status(-25308) }
                    return stored
                }
            },
            write: { [self] data in
                try lock.withLock {
                    if broken == .write { throw Failure.status(-25308) }
                    stored = data
                    written += 1
                }
            },
            delete: { [self] in
                try lock.withLock {
                    if broken == .delete { throw Failure.status(-25308) }
                    stored = nil
                }
            })
    }
}
