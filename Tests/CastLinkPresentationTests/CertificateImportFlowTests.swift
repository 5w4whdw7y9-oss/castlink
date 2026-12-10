import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 界面这一头导入 MFi 证书的几步（`CertificateImportFlow`，`CastViewModel` 照它做）：什么时候叫导入的那一头丢掉
/// 选了一半的、哪个结果作数。
final class CertificateImportFlowTests: XCTestCase {
    private let chain = AccessoryIdentityImportOutcome(chosen: [.certificateChain])
    private let key = AccessoryIdentityImportOutcome(chosen: [.privateKey])
    private let stored = AccessoryIdentityImportOutcome(stored: true)

    /// 文件选择里什么都没选就收起来：不交，也不算选过。
    func testNothingPickedIsNotHandedOver() {
        var flow = CertificateImportFlow()
        XCTAssertNil(flow.picked(fileCount: 0))
        XCTAssertFalse(flow.mayHoldDraft)
        XCTAssertFalse(flow.discard(), "没交过文件：不用叫导入的那一头丢")
    }

    /// 一个个选：先选的一样留着，界面说还差哪样；两样齐了、存好了，那一句撤掉，也没有可丢的了。
    func testChoosingOneAtATimeKeepsTheFirstUntilStored() throws {
        var flow = CertificateImportFlow()
        let first = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertTrue(flow.mayHoldDraft, "交出去那一刻起，导入的那一头就可能暂存着东西")
        flow.added(chain, epoch: first)
        XCTAssertEqual(flow.outcome, chain)
        let second = try XCTUnwrap(flow.picked(fileCount: 1))
        flow.added(stored, epoch: second)
        XCTAssertNil(flow.outcome, "存好了：状态那一行自己会变，这一句不留")
        XCTAssertFalse(flow.mayHoldDraft)
        XCTAssertFalse(flow.discard())
    }

    /// App 退到后台、在文件选择里点取消：选了一半的丢掉，界面上那一句撤掉；丢过一次不再叫第二次。
    func testDiscardingDropsWhatWasChosenSoFar() throws {
        var flow = CertificateImportFlow()
        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        XCTAssertTrue(flow.discard(), "要叫导入的那一头丢：里面可能已经有私钥")
        XCTAssertNil(flow.outcome)
        XCTAssertFalse(flow.mayHoldDraft)
        XCTAssertFalse(flow.discard())
    }

    /// 文件选择盖着的时候底下那一页就算报了「消失」也不丢——一个个选就是选一个、回来、再选一个；真离开了才丢。
    func testThePageDisappearingUnderTheFilePickerDoesNotDiscard() throws {
        var flow = CertificateImportFlow()
        flow.added(key, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        XCTAssertFalse(flow.pageDisappeared(pickerShown: true))
        XCTAssertEqual(flow.outcome, key, "先选的那一样还在")
        XCTAssertTrue(flow.mayHoldDraft)
        XCTAssertTrue(flow.pageDisappeared(pickerShown: false), "换了标签、推进别的页：丢")
        XCTAssertNil(flow.outcome)
    }

    /// 交出去的那一次还没答、人已经离开了那一页：答回来的结果不作数，刚撤掉的那一句不再冒出来。
    /// 丢之后再选的照常。
    func testAResultThatComesBackAfterDiscardingIsIgnored() throws {
        var flow = CertificateImportFlow()
        let early = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertTrue(flow.discard(), "交出去了还没答：照样要叫那一头丢")
        flow.added(chain, epoch: early)
        XCTAssertNil(flow.outcome, "丢过之后才回来的不作数")
        XCTAssertFalse(flow.mayHoldDraft, "那一头的暂存由排在后面的那一次丢清掉")

        let later = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertNotEqual(later, early)
        flow.added(key, epoch: later)
        XCTAssertEqual(flow.outcome, key)
        XCTAssertTrue(flow.discard())
    }

    /// 「正在读取所选文件」说到什么时候：交出去到答回来。丢过之后那一次还没答的，界面上不再说（那一句已经撤了、
    /// 结果也不作数），可那一头还可能暂存着东西；丢之后再交的照常说。
    func testReadingLastsFromHandingOverUntilTheAnswer() throws {
        var flow = CertificateImportFlow()
        XCTAssertFalse(flow.isReading)
        let first = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertTrue(flow.isReading)
        flow.added(chain, epoch: first)
        XCTAssertFalse(flow.isReading)

        let second = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertTrue(flow.discard())
        XCTAssertFalse(flow.isReading, "离开那一页了：不再说正在读取")
        XCTAssertTrue(flow.mayHoldDraft, "那一头还在读：读回来的可能是私钥")
        let third = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertTrue(flow.isReading)
        flow.added(key, epoch: second)
        XCTAssertTrue(flow.isReading, "先前那一次答回来了，这一次还没答")
        flow.added(key, epoch: third)
        XCTAssertFalse(flow.isReading)
        XCTAssertEqual(flow.outcome, key)
    }

    /// 连着交了两次（没丢过）：头一次存好了、第二次只收下一样——那一头又暂存着东西了，该丢时还得叫它丢。
    func testASecondBatchAfterStoringCountsAsADraftAgain() throws {
        var flow = CertificateImportFlow()
        let first = try XCTUnwrap(flow.picked(fileCount: 2))
        let second = try XCTUnwrap(flow.picked(fileCount: 1))
        flow.added(stored, epoch: first)
        XCTAssertTrue(flow.mayHoldDraft, "第二次还没答")
        flow.added(chain, epoch: second)
        XCTAssertEqual(flow.outcome, chain)
        XCTAssertTrue(flow.discard())
    }

    /// 系统的文件选择自己出了错：说一句通用的，先前选的照样在；这一句没有暂存可丢，离开那一页时也撤掉。
    func testAFailingFilePickerSaysSoAndKeepsWhatWasChosen() throws {
        var flow = CertificateImportFlow()
        flow.pickerFailed()
        XCTAssertEqual(flow.outcome, AccessoryIdentityImportOutcome(problem: .other))
        XCTAssertFalse(flow.pageDisappeared(pickerShown: false), "没交过文件：不用叫那一头丢")
        XCTAssertNil(flow.outcome, "那一句照样撤掉")

        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        flow.pickerFailed()
        XCTAssertEqual(
            flow.outcome, AccessoryIdentityImportOutcome(chosen: [.certificateChain], problem: .other))
    }

    /// 移除：选了一半的一并不要；移除没成说一句，成了不说；等结果的工夫又丢过的不说。
    func testRemovingDropsTheDraftAndSaysWhenItFails() throws {
        var flow = CertificateImportFlow()
        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        let removing = flow.willRemove()
        XCTAssertNil(flow.outcome)
        XCTAssertFalse(flow.mayHoldDraft)
        flow.removed(true, epoch: removing)
        XCTAssertNil(flow.outcome)

        let again = flow.willRemove()
        flow.removed(false, epoch: again)
        XCTAssertEqual(flow.outcome, AccessoryIdentityImportOutcome(problem: .notRemoved))
        XCTAssertEqual(
            CastCopy.chineseSimplified.certificateProblem(.notRemoved), "无法移除 MFi 证书，请重试。")

        let third = flow.willRemove()
        _ = flow.discard()
        flow.removed(false, epoch: third)
        XCTAssertNil(flow.outcome, "已经离开那一页了：不再说")
    }

    // MARK: 从失败的那一行点进来换的：存好了接着投它

    /// 一个个选：记着是从哪一行来的，头一个文件收下时不交；两样齐了、存好的那一下交出那一行，只交这一次。
    func testStoringHandsBackTheRowTheImportWasStartedFromOnce() throws {
        var flow = CertificateImportFlow()
        flow.willChoose(thenCast: "car-1")
        XCTAssertNil(flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1))), "还没存：不投")
        XCTAssertEqual(flow.castsAfterStoring, "car-1", "跨几次选文件都记着")
        flow.willChoose(thenCast: "car-1")
        XCTAssertEqual(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))), "car-1")
        XCTAssertNil(flow.castsAfterStoring, "交出去就忘：下一回存好不再投它")
        XCTAssertNil(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))))
    }

    /// 从设置、首页顶上那一组点的导入：存好了不替用户投；先前记着的那一台也忘掉——这一回不是从失败那里来的。
    func testAnImportStartedElsewhereDoesNotCast() throws {
        var flow = CertificateImportFlow()
        flow.willChoose(thenCast: nil)
        XCTAssertNil(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))))

        flow.willChoose(thenCast: "car-1")
        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        flow.willChoose(thenCast: nil)
        XCTAssertNil(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))), "改从设置里选了：不投")
    }

    /// 读文件的那一段可能很久。这期间用户自己点了开始或停止投屏：记着的那一台忘掉——存好了不再替他投原来失败的
    /// 那一台。别的都不动：交出去的那一次照样作数、
    /// 照样存，界面上「正在读取」那一句照旧；选了一半的也照旧在。之后再从失败那里点进来，照样记着。
    func testTheUserStartingOrStoppingACastForgetsTheRowToCastButKeepsTheImport() throws {
        var flow = CertificateImportFlow()
        flow.willChoose(thenCast: "car-1")
        let handed = try XCTUnwrap(flow.picked(fileCount: 2))
        XCTAssertTrue(flow.isReading)
        flow.userStartedOrStoppedCasting()
        XCTAssertNil(flow.castsAfterStoring)
        XCTAssertTrue(flow.isReading, "文件还在读：那一句照旧")
        XCTAssertTrue(flow.mayHoldDraft)
        XCTAssertEqual(flow.epoch, handed, "没丢：交出去的那一次照样作数")
        XCTAssertNil(flow.added(stored, epoch: handed), "存好了，可是不投")
        XCTAssertNil(flow.outcome)
        XCTAssertFalse(flow.isReading)

        // 一个个选、头一样收下之后点的：选了一半的还在，接着选第二样照样存，只是不投
        flow.willChoose(thenCast: "car-1")
        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        flow.userStartedOrStoppedCasting()
        XCTAssertEqual(flow.outcome, chain, "已经选了哪样、还差哪样照旧说")
        XCTAssertTrue(flow.mayHoldDraft)
        XCTAssertNil(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))))

        // 没记着哪一台时点开始 / 停止：什么都不变
        var idle = CertificateImportFlow()
        idle.userStartedOrStoppedCasting()
        XCTAssertEqual(idle, CertificateImportFlow())

        // 之后再从失败的那一行点进来：照样记着、存好照样交出来
        flow.willChoose(thenCast: "car-2")
        XCTAssertEqual(flow.added(stored, epoch: try XCTUnwrap(flow.picked(fileCount: 1))), "car-2")
    }

    /// 选了一半丢了（退到后台、点取消、离开那一页）、移除了：记着的那一台跟着忘。丢之前交出去的那一次就算存好了
    /// 回来也不作数，不投。
    func testDiscardingForgetsTheRowToCast() throws {
        var flow = CertificateImportFlow()
        flow.willChoose(thenCast: "car-1")
        flow.added(chain, epoch: try XCTUnwrap(flow.picked(fileCount: 1)))
        _ = flow.discard()
        XCTAssertNil(flow.castsAfterStoring)

        flow.willChoose(thenCast: "car-1")
        let handed = try XCTUnwrap(flow.picked(fileCount: 1))
        XCTAssertFalse(flow.pageDisappeared(pickerShown: true), "文件选择盖着：不算离开")
        XCTAssertEqual(flow.castsAfterStoring, "car-1")
        _ = flow.pageDisappeared(pickerShown: false)
        XCTAssertNil(flow.added(stored, epoch: handed), "离开那一页之后才回来的结果：不投")

        flow.willChoose(thenCast: "car-1")
        _ = flow.willRemove()
        XCTAssertNil(flow.castsAfterStoring)
    }
}
