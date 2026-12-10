import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

private let fullHD = NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false)

/// 存取、转交那几条用例里拿来当「配过的」两个密度：数本身无所谓，只要互不相同。
private let dense = InterfaceSizeChoice.dotsPerInch(244)
private let sparse = InterfaceSizeChoice.dotsPerInch(135)

/// 记着被怎么调过的内容源：给过什么显示设定、启动的那一刻已经给过哪些。
private final class DisplayRecordingSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("display-recording")
    let capabilities: SourceCapabilities
    private let lock = NSLock()
    private var given: [SourceDisplay] = []
    private var givenAtStart: [[SourceDisplay]] = []
    private var injectedEvents: [InputEvent] = []
    private var reformats: [NegotiatedFormat] = []
    private var givenAtReformat: [[SourceDisplay]] = []
    private var stops = 0
    private var listening = false
    /// 中途换不换得了格式。
    private let followsReformat: Bool

    init(picturesLater: Bool, followsReformat: Bool = true) {
        self.followsReformat = followsReformat
        capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false,
            firstPictureComesLater: picturesLater)
    }

    var displays: [SourceDisplay] { lock.withLock { given } }
    var displaysAtEachStart: [[SourceDisplay]] { lock.withLock { givenAtStart } }
    var displaysAtEachReformat: [[SourceDisplay]] { lock.withLock { givenAtReformat } }
    var injected: [InputEvent] { lock.withLock { injectedEvents } }
    var reformatted: [NegotiatedFormat] { lock.withLock { reformats } }
    var stopCount: Int { lock.withLock { stops } }
    var hasListener: Bool { lock.withLock { listening } }

    func useDisplay(_ display: SourceDisplay) { lock.withLock { given.append(display) } }
    private var microphoneBlocks: [MicrophoneAudio] = []
    var microphoneAudio: [MicrophoneAudio] { lock.withLock { microphoneBlocks } }
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        AsyncStream { continuation in
            continuation.yield(MicrophoneRequest(sampleRate: 16000))
            continuation.finish()
        }
    }
    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) { lock.withLock { microphoneBlocks.append(audio) } }
    private var audioHolds: [Bool] = []
    /// 被告知过的「声音归不归接收端别的音源」，按先后。
    var receiverHolds: [Bool] { lock.withLock { audioHolds } }
    func setReceiverHoldsAudio(_ held: Bool) async { lock.withLock { audioHolds.append(held) } }
    /// 这个源说对端把声音要回去了一次（一条给一次就结束的流）。
    func audioReclaims() async -> AsyncStream<Void> {
        AsyncStream { continuation in
            continuation.yield(())
            continuation.finish()
        }
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        lock.withLock { givenAtStart.append(given) }
        return AsyncStream { $0.finish() }
    }

    func inject(_ event: InputEvent) async { lock.withLock { injectedEvents.append(event) } }
    func reformat(to format: NegotiatedFormat) async -> Bool {
        lock.withLock {
            reformats.append(format)
            givenAtReformat.append(given)
        }
        return followsReformat
    }
    func stop() async { lock.withLock { stops += 1 } }
    func endingBeforeFirstPicture() async -> ContentSourceEnding? { .phoneDidNotConnect }
    func endingAfterPicture() async -> ContentSourceInterruption? { .phoneDidNotReturn }
    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        lock.withLock { listening = true }
    }
}

/// 「车载界面大小」：算法那一处（`InterfaceSizing`）、每台接收端存的那一份、启动内容源之前把毫米交过去的那一层。
final class InterfaceSizeTests: XCTestCase {
    private let env = RuntimeEnv(
        clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())

    // MARK: 算法（配的是屏幕每英寸多少像素，「自动」是手机正好按像素直接画的那个）

    /// 「自动」（没选过；旧的「大」「小」也算）：高不少于 720 的照 3 倍图折，不到的照 2 倍图折。
    func testAutomaticReportsTheWidthAtWhichThePhoneDrawsThePixelsDirectly() {
        func sizes(_ resolution: InterfaceSizeResolution) -> [Double?] {
            [
                resolution.physicalWidthMM, resolution.physicalHeightMM,
                resolution.canvasWidth.map(Double.init), resolution.canvasHeight.map(Double.init),
            ]
        }
        let choice: InterfaceSizeChoice? = nil
        do {
            let why = "自动"
            func automatic(_ width: Int, _ height: Int) -> [Double?] {
                sizes(InterfaceSizing.resolve(choice, width: width, height: height))
            }
            // 真机：1920×1080 报 241×136，手机 3 倍图、两块画布都是 1920×1080。
            let browser = InterfaceSizing.resolve(choice, width: 1920, height: 1080)
            XCTAssertEqual(sizes(browser), [241, 136, 1920, 1080], why)
            XCTAssertTrue(browser.isPixelExact(width: 1920, height: 1080), why)
            XCTAssertEqual(browser.scale(toPixelWidth: 1920), 1)
            // 真机：亿连 1904×672 报 358×126，手机 2 倍图、按 1904×672 画。358 是 1904 ÷ 5.31 = 358.57 往下取的。
            let car = InterfaceSizing.resolve(choice, width: 1904, height: 672)
            XCTAssertEqual(sizes(car), [358, 126, 1904, 672], why)
            XCTAssertTrue(car.isPixelExact(width: 1904, height: 672), why)
            // 下面都是照同一条线算的，真机上没跑过。
            // 3 倍图、有正好对上的整数：3840×2160 是 482；正好 720 高的取最近的那个（1920×720 是 241，1592×720
            // 是 199，1280×720 是 160）。
            XCTAssertEqual(automatic(3840, 2160), [482, 271, 3840, 2160], why)
            XCTAssertEqual(automatic(1920, 720), [241, 90, 1920, 720], why)
            XCTAssertEqual(automatic(1592, 720), [199, 90, 1592, 720], why)
            XCTAssertEqual(automatic(1280, 720), [160, 90, 1280, 720], why)
            // 3 倍图、没有正好对上的整数：取最近的（2560 ÷ 7.965 = 321.4；1592 ÷ 7.965 = 199.9），画布不说。
            XCTAssertEqual(automatic(2560, 1440), [321, 181, nil, nil], why)
            XCTAssertEqual(automatic(1592, 896), [200, 113, nil, nil], why)
            XCTAssertEqual(automatic(2562, 1440), [322, 181, nil, nil], "2562 ÷ 7.965 = 321.7：四舍五入，不是截")
            let unknown = InterfaceSizing.resolve(choice, width: 2560, height: 1440)
            XCTAssertNil(unknown.scale(toPixelWidth: 2560), "不知道画布，就不说缩了多少")
            XCTAssertFalse(unknown.isPixelExact(width: 2560, height: 1440), "不知道的不算")
            // 2 倍图：往下取（1280 ÷ 5.31 = 241.05 → 241；1910 ÷ 5.31 = 359.7 → 359，不是 360）。
            XCTAssertEqual(automatic(1280, 480), [241, 90, 1280, 480], why)
            XCTAssertEqual(automatic(1910, 718), [359, 135, 1910, 718], why)
            // 2 倍图下画布只在宽高都是偶数、不少于 480 高时说。
            XCTAssertEqual(automatic(1905, 672), [358, 126, nil, nil], why)
            XCTAssertEqual(automatic(1904, 673), [358, 127, nil, nil], why)
            XCTAssertEqual(automatic(800, 478), [150, 90, nil, nil], why)
            // 算出来超过手机认的上限：报贴着上限的数，画布不说（3990×2244 正好对上的是 501；竖着的 1000×4000
            // 算出来是 126，可高要 504，退到高正好 500 的 125）。
            XCTAssertEqual(automatic(3990, 2244), [500, 281, nil, nil], why)
            XCTAssertEqual(automatic(1000, 4000), [125, 500, nil, nil], why)
            XCTAssertEqual(automatic(1000, 4001), [124, 496, nil, nil], "高正好过线的往下取：125 的高是 500.1")
            // 算出来不到 2 的（很小的屏）报 2：手机要大于 1 的整数。
            XCTAssertEqual(automatic(8, 8), [2, 2, nil, nil], why)
            // 很扁的屏：高取整之后像素不再是正方形的（376×9.4 取成 9 差了 4%），不单独报高，画布也不说。
            XCTAssertEqual(automatic(2000, 50), [376, nil, nil, nil], why)
            // 像素不成立，或者扁到高折出来不足 1 毫米（10000×10 报上限 500，高只有 0.5）：报一直以来的 200。
            XCTAssertEqual(automatic(0, 0), [200, nil, nil, nil], why)
            XCTAssertEqual(automatic(1920, -1), [200, nil, nil, nil], why)
            XCTAssertEqual(automatic(10000, 10), [200, nil, nil, nil], why)
        }
        XCTAssertEqual(InterfaceSizing.defaultPhysicalWidthMM, 200)
    }

    /// 界面上显示的「自动（202）」「自动（135）」：自动的毫米折回去的密度。
    func testTheAutomaticDensityIsWhatTheAutomaticWidthAmountsTo() {
        func automatic(_ width: Int, _ height: Int) -> Double {
            InterfaceSizing.automaticDPI(width: width, height: height)
        }
        XCTAssertEqual(automatic(1920, 1080), 1920 * 25.4 / 241, accuracy: 1e-9)
        XCTAssertEqual(automatic(1920, 1080).rounded(), 202)
        XCTAssertEqual(automatic(1904, 672), 1904 * 25.4 / 358, accuracy: 1e-9)
        XCTAssertEqual(automatic(1904, 672).rounded(), 135)
        XCTAssertEqual(automatic(3840, 2160).rounded(), 202)
        XCTAssertEqual(automatic(1280, 480).rounded(), 135)
        // 没有像素：3 倍图那一种的名义值（3 × 2.655 × 25.4）。
        XCTAssertEqual(automatic(0, 1080), 202.311, accuracy: 1e-9)
        XCTAssertEqual(automatic(1920, 0), 202.311, accuracy: 1e-9)
    }

    /// 配了每英寸像素数：宽 = 像素宽 × 25.4 ÷ 密度，四舍五入；高按像素比例折、取整。手机怎么画不说。
    func testADensityIsTurnedIntoWholeMillimetresFromThePixelsAtHand() {
        func sizes(_ density: Double, _ width: Int, _ height: Int) -> [Double?] {
            let resolution = InterfaceSizing.resolve(.dotsPerInch(density), width: width, height: height)
            XCTAssertNil(resolution.rejectedDotsPerInch, "\(density) @ \(width)x\(height)")
            XCTAssertNil(resolution.rejectedPhysicalWidthMM)
            return [
                resolution.physicalWidthMM, resolution.physicalHeightMM,
                resolution.canvasWidth.map(Double.init), resolution.canvasHeight.map(Double.init),
            ]
        }
        // 真机上跑过的几组毫米都折得出来：1904×672 配 244 是 198×70，配 152 是 318×112。
        XCTAssertEqual(sizes(160, 1920, 1080), [305, 172, nil, nil])
        XCTAssertEqual(sizes(244, 1904, 672), [198, 70, nil, nil])
        XCTAssertEqual(sizes(152, 1904, 672), [318, 112, nil, nil])
        XCTAssertEqual(sizes(120.5, 1904, 672), [401, 142, nil, nil], "带小数的密度照算")
        // 四舍五入，不是截：1920 × 25.4 ÷ 135 = 361.2 → 361；÷ 134.9 = 361.51 → 362。
        XCTAssertEqual(sizes(135, 1920, 1080), [361, 203, nil, nil])
        XCTAssertEqual(sizes(134.9, 1920, 1080), [362, 204, nil, nil])
        // 折出来正好是「自动」的那个毫米：就是自动的那一份，带着画布。
        XCTAssertEqual(sizes(202, 1920, 1080), [241, 136, 1920, 1080])
        XCTAssertEqual(sizes(135, 1904, 672), [358, 126, 1904, 672])
        // 同一个密度，换一块屏毫米跟着变：存的是密度，不是毫米。
        XCTAssertEqual(sizes(135, 1280, 480), [241, 90, 1280, 480])
        XCTAssertEqual(sizes(135, 2560, 1440), [482, 271, nil, nil])
        // 很扁的屏上高不成样子时不单独报高（和「自动」一样）。
        XCTAssertEqual(sizes(135, 2000, 50), [376, nil, nil, nil])
    }

    /// 能填的密度：折成整数毫米之后宽、高都大于 1、不超过 500。界面拿它拦，也拿范围告诉用户能填多少。
    func testADensityIsAcceptedOnlyIfTheWholeMillimetresItAmountsToAreWithinWhatThePhoneAccepts() {
        func accepts(_ density: Double, _ width: Int, _ height: Int) -> Bool {
            InterfaceSizing.accepts(dotsPerInch: density, width: width, height: height)
        }
        // 1904×672：宽 500 毫米是 96.7。97 折出来 499，行；96 折出来 504，不行；96.7 折出来 500，行。
        XCTAssertTrue(accepts(97, 1904, 672))
        XCTAssertTrue(accepts(96.7, 1904, 672))
        XCTAssertFalse(accepts(96, 1904, 672))
        // 上头统一封在 600：只按「毫米大于 1」折是上万，没有意义。
        XCTAssertEqual(InterfaceSizing.maxDotsPerInch, 600)
        XCTAssertTrue(accepts(600, 1904, 672))
        XCTAssertFalse(accepts(600.5, 1904, 672))
        XCTAssertFalse(accepts(601, 1904, 672))
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 1904, height: 672), 97...600)
        // 很小的屏上头到不了 600：取整之后宽、高要大于 1。20×20 配 338 是 1.503 毫米取成 2，行；339 是 1.4985
        // 取成 1，不行。
        XCTAssertTrue(accepts(338, 20, 20))
        XCTAssertFalse(accepts(339, 20, 20))
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 20, height: 20), 2...338)
        // 还不知道像素的接收端，界面按这个宽松的范围收。
        XCTAssertEqual(InterfaceSizing.dotsPerInchRangeWithoutPixels, 50...600)
        // 高是取整之后才比的。1000×2001 配 101.6：宽 250、高 500.25 取成 500，认。80×28 配 508：宽 4、高 1.4
        // 取成 1，不认；配 406：宽 5、高 1.75 取成 2，认。范围跟着：80×28 是 5…451，上头由高定。
        XCTAssertTrue(accepts(101.6, 1000, 2001))
        XCTAssertFalse(accepts(508, 80, 28))
        XCTAssertTrue(accepts(406, 80, 28))
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 80, height: 28), 5...451)
        // 竖着的小屏上头由宽定：20×60 配 400 宽取成 1（高有 3），不认；范围是 4…338（下头由高不过 500 定）。
        XCTAssertFalse(accepts(400, 20, 60))
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 20, height: 60), 4...338)
        // 范围里的每一个都认，两头外面紧挨着的不认（几种屏，含竖着的——下限按高算）。
        let screens = [
            (1920, 1080), (1904, 672), (3840, 2160), (1280, 480), (1080, 1920), (800, 448), (20, 20),
        ]
        for (width, height) in screens {
            guard let range = InterfaceSizing.dotsPerInchRange(width: width, height: height) else {
                XCTFail("\(width)x\(height)")
                continue
            }
            XCTAssertTrue(accepts(Double(range.lowerBound), width, height), "\(width)x\(height)")
            XCTAssertTrue(accepts(Double(range.upperBound), width, height), "\(width)x\(height)")
            XCTAssertFalse(accepts(Double(range.lowerBound - 1), width, height), "\(width)x\(height)")
            XCTAssertFalse(accepts(Double(range.upperBound + 1), width, height), "\(width)x\(height)")
            for density in stride(from: range.lowerBound, through: min(range.upperBound, 800), by: 7) {
                XCTAssertTrue(accepts(Double(density), width, height), "\(density) @ \(width)x\(height)")
            }
            XCTAssertTrue(range.contains(Int(InterfaceSizing.automaticDPI(width: width, height: height))))
        }
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 1920, height: 1080)?.lowerBound, 98)
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 1080, height: 1920)?.lowerBound, 98, "竖着的按高算")
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 3840, height: 2160)?.lowerBound, 195)
        // 不是数的、不是正数的、没有像素的都不认；没有像素也没有范围。
        for bad in [0, -135, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertFalse(accepts(bad, 1920, 1080), "\(bad)")
            XCTAssertNil(InterfaceSizing.physicalWidthMM(forDotsPerInch: bad, width: 1920), "\(bad)")
        }
        XCTAssertFalse(accepts(135, 0, 1080))
        XCTAssertFalse(accepts(135, 1920, 0))
        XCTAssertNil(InterfaceSizing.physicalWidthMM(forDotsPerInch: 135, width: 0))
        XCTAssertFalse(accepts(135, 1920, -1080))
        XCTAssertFalse(accepts(135, -1920, 1080))
        // 像素不是正数的没有范围。很窄又没有高的（10×0）不拦会被当成「1…1」；负得厉害的不拦会在算起点时溢出
        // （这道闸被当成多余的删过一回）。
        let noScreens = [
            (0, 1080), (1920, 0), (0, 0), (10, 0), (19, 0), (1, 0), (-1920, 1080), (1920, -1080),
            (-1920, -1080), (-100, 100), (-5, 10), (Int.min, Int.min), (Int.min, 1080), (1920, Int.min),
        ]
        for (width, height) in noScreens {
            XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: width, height: height), "\(width)x\(height)")
            XCTAssertFalse(accepts(1, width, height), "\(width)x\(height)")
            XCTAssertFalse(accepts(135, width, height), "\(width)x\(height)")
        }
        XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: 100_001, height: 1080), "大得不像屏幕的不算")
        XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: Int.max, height: 1080), "再大也只是不算，不出错")
        XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: 1080, height: Int.max))
        // 宽到 500 毫米要的密度已经过了 600 的屏，一个都填不了（12000 宽要 609 起）；11000 宽的还有 559…600。
        XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: 12_000, height: 6_000))
        XCTAssertEqual(InterfaceSizing.dotsPerInchRange(width: 11_000, height: 6_000), 559...600)
        // 长宽差几百倍的屏一个整数都填不了：宽不过 500 时高已经不到 1 毫米了。
        XCTAssertNil(InterfaceSizing.dotsPerInchRange(width: 2_000, height: 2))
        XCTAssertEqual(InterfaceSizing.physicalWidthMM(forDotsPerInch: 135, width: 1904), 358)
        XCTAssertEqual(InterfaceSizing.physicalWidthMM(forDotsPerInch: 0.001, width: 1904), 48_361_600)
    }

    /// 存着的密度在这块屏上折出来的毫米手机不认（存的时候还不知道像素，或者换了屏）：不用，按「自动」算，
    /// 存着的数原样留在结果里。
    func testADensityThisScreenCannotTakeFallsBackToAutomaticAndIsKeptInTheResult() {
        // 135 配 3840×2160 是 723 毫米，过了 500。
        let tooLarge = InterfaceSizing.resolve(.dotsPerInch(135), width: 3840, height: 2160)
        XCTAssertEqual([tooLarge.physicalWidthMM, tooLarge.physicalHeightMM], [482, 271], "按自动报")
        XCTAssertEqual([tooLarge.canvasWidth, tooLarge.canvasHeight], [3840, 2160])
        XCTAssertEqual(tooLarge.rejectedDotsPerInch, 135)
        XCTAssertNil(tooLarge.rejectedPhysicalWidthMM)
        for bad in [0, -1, 60, 601, 20_000, Double.infinity] {
            let resolution = InterfaceSizing.resolve(.dotsPerInch(bad), width: 1904, height: 672)
            XCTAssertEqual([resolution.physicalWidthMM, resolution.physicalHeightMM], [358, 126], "\(bad)")
            XCTAssertEqual(resolution.rejectedDotsPerInch, bad, "\(bad)")
        }
        let notANumber = InterfaceSizing.resolve(.dotsPerInch(.nan), width: 1904, height: 672)
        XCTAssertEqual(notANumber.physicalWidthMM, 358)
        XCTAssertEqual(notANumber.rejectedDotsPerInch?.isNaN, true)
        // 用上了的不留；自动和直接填毫米的也没有这一项。
        XCTAssertNil(InterfaceSizing.resolve(.dotsPerInch(160), width: 1904, height: 672).rejectedDotsPerInch)
        XCTAssertNil(InterfaceSizing.resolve(nil, width: 1904, height: 672).rejectedDotsPerInch)
        XCTAssertNil(
            InterfaceSizing.resolve(.physicalWidth(millimeters: 0), width: 1904, height: 672)
                .rejectedDotsPerInch)
    }

    /// 像素能挑的接收端在「自动」下问「该要多大的画面」：不超过给的尺寸、手机又正好按它直接画的最大的那一个。
    /// 数都是照算法算的；真机上跑过的只有 1920×1080 和 1904×672。
    func testThePixelSizeToAskForIsTheLargestOneThePhoneDrawsExactlyWithinWhatWasGiven() {
        func size(_ width: Int, _ height: Int, _ choice: InterfaceSizeChoice? = nil) -> [Int] {
            let found = InterfaceSizing.pixelSize(near: width, height: height, for: choice)
            return [found.width, found.height]
        }
        let choice: InterfaceSizeChoice? = nil
        do {
            // 自己就行的原样用。
            XCTAssertEqual(size(1920, 1080, choice), [1920, 1080])
            XCTAssertEqual(size(3840, 2160, choice), [3840, 2160])
            XCTAssertEqual(size(1600, 900, choice), [1600, 900])
            XCTAssertEqual(size(1930, 720, choice), [1930, 720], "正好 240 点高的：偶数宽都行")
            XCTAssertEqual(size(1931, 720, choice), [1930, 720], "奇数宽先取成偶数：取完就行的不再往下挪")
            // 不行的把宽往下挪到最近的「整数毫米对应的宽」，高不动：2560×1440 → 2556×1440（321 毫米）。
            XCTAssertEqual(size(2560, 1440, choice), [2556, 1440])
            XCTAssertEqual(size(1707, 960, choice), [1704, 960], "奇数先取成偶数，再挪：214 毫米是 1704")
            XCTAssertEqual(size(1921, 1081, choice), [1920, 1080], "取成偶数就行的不再挪")
            XCTAssertEqual(size(2566, 1441, choice), [2564, 1440], "322 毫米是 2564：不超过给的宽里最大的那个")
        }
        // 给出来的尺寸，照它去问该报多少毫米，画布确实就是它自己；而且不比给的大、宽最多窄 8 像素。
        for width in stride(from: 1600, through: 3980, by: 37) {
            let height = width * 9 / 16
            let found = InterfaceSizing.pixelSize(near: width, height: height, for: nil)
            let resolved = InterfaceSizing.resolve(nil, width: found.width, height: found.height)
            XCTAssertTrue(
                resolved.isPixelExact(width: found.width, height: found.height), "\(width)x\(height)")
            XCTAssertLessThanOrEqual(found.width, width)
            XCTAssertGreaterThanOrEqual(found.width, width - 9, "\(width)x\(height)")
            XCTAssertEqual(found.height, height - height % 2, "\(width)x\(height)")
        }
        // 2 倍图那一种（480 到 718 高）：取成偶数就行（1904×672 是真机上跑过的那一组）。
        XCTAssertEqual(size(1904, 672), [1904, 672])
        XCTAssertEqual(size(1905, 673), [1904, 672])
        XCTAssertEqual(size(1281, 719), [1280, 718])
        XCTAssertEqual(size(1281, 481), [1280, 480])
        // 3 倍图那一种里宽不大的也一样挪：1592×896 → 1586×896（199 毫米）。
        XCTAssertEqual(size(1592, 896), [1586, 896])
        // 给不出来的原样返回（不取偶数、不挪）：配了密度或者直接填了毫米的（屏幕多少像素就要多少）；不到 480 高
        // 的；往下挪也对不上的（竖着的屏高对不上）；宽到要报 500 毫米以上的。
        XCTAssertEqual(size(2561, 1441, .physicalWidth(millimeters: 241.2)), [2561, 1441])
        XCTAssertEqual(size(2561, 1441, .dotsPerInch(160)), [2561, 1441])
        XCTAssertEqual(size(1905, 673, .dotsPerInch(135)), [1905, 673])
        XCTAssertEqual(size(801, 479), [801, 479])
        // 2 倍图那一种里宽到要报 500 毫米以上的（过了 2660 像素）：不挪。2660 自己还行。
        XCTAssertEqual(size(2660, 600), [2660, 600])
        XCTAssertEqual(size(2662, 600), [2662, 600])
        XCTAssertEqual(size(2700, 600), [2700, 600])
        XCTAssertEqual(size(1601, 2001), [1601, 2001])
        XCTAssertEqual(size(5121, 2881), [5121, 2881])
        XCTAssertEqual(size(0, 0), [0, 0])
    }

    /// 进阶里直接填的毫米取成整数再报：手机只认整数（真机上报 361.6 它记成 361），我们自己四舍五入，记下来的
    /// 和手机用的才是同一个数。认不认只看填的那个数（和 `accepts` 同一条线：大于 1、不超过 500，宽和按像素
    /// 宽高比折出来的高都算）；不认的不用，按没选过算，填的数原样留在结果里好记下来。
    func testADirectWidthIsRoundedToWholeMillimetresWithinWhatThePhoneAccepts() {
        for (typed, sent, width, height) in [
            (241.2, 241.0, 1920, 1080), (361.6, 362, 1920, 1080), (400, 400, 1904, 672),
            (443, 443, 2348, 1080), (500, 500, 2348, 1080), (499.6, 500, 2348, 1080), (1.8, 2, 1920, 1080),
            (125, 125, 1920, 1080),
            // 取整不低于 2（手机要大于 1 的整数）：竖着的屏上 1.4 是认的，四舍五入是 1，报 2。
            (1.4, 2, 1080, 1920),
            // 往上取会让折出来的高超过 500 的，往下取：宽 249.8 的高是 499.9，取成 250 高就是 500.25 了。
            (249.8, 249, 1000, 2001),
            // 贴着下限的往上取：宽 2.3 的高是 1.05，取成 2 高就只有 0.91 了。
            (2.3, 3, 2200, 1000),
        ] {
            XCTAssertTrue(
                InterfaceSizing.accepts(physicalWidthMM: typed, width: width, height: height),
                "\(typed) @ \(width)x\(height)：`accepts` 认的，`resolve` 就用")
            let resolution = InterfaceSizing.resolve(
                .physicalWidth(millimeters: typed), width: width, height: height)
            XCTAssertEqual(resolution.physicalWidthMM, sent, "\(typed) @ \(width)x\(height)")
            XCTAssertNil(resolution.rejectedPhysicalWidthMM, "\(typed)")
            XCTAssertNil(resolution.physicalHeightMM, "高不单独定，内容源按宽高比折")
            XCTAssertNil(resolution.canvasWidth, "直接填的：手机画多大看它自己的设置，不说")
        }
        // 没用上的按没选过算：1920×1080 上没选过报的是 241×136、画布就是像素。
        // 500.4 四舍五入是 500，可填的数本身超了：不认（`accepts` 说不认的，`resolve` 不悄悄规整进来）。
        for bad in [0, -5, 1, 1.4, 500.1, 500.4, 500.6, 1200, Double.infinity] {
            XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: bad, width: 1920, height: 1080), "\(bad)")
            let resolution = InterfaceSizing.resolve(
                .physicalWidth(millimeters: bad), width: 1920, height: 1080)
            XCTAssertEqual(resolution.physicalWidthMM, 241, "\(bad)")
            XCTAssertEqual(resolution.physicalHeightMM, 136, "\(bad)")
            XCTAssertTrue(resolution.isPixelExact(width: 1920, height: 1080), "\(bad)")
            XCTAssertEqual(resolution.rejectedPhysicalWidthMM, bad, "\(bad)")
        }
        let notANumber = InterfaceSizing.resolve(
            .physicalWidth(millimeters: .nan), width: 1920, height: 1080)
        XCTAssertEqual(notANumber.physicalWidthMM, 241)
        XCTAssertEqual(notANumber.rejectedPhysicalWidthMM?.isNaN, true)
        // 填的数认、可取不出一个手机认的整数（长宽差几百倍的屏：1.2 毫米宽、480 高，取成 2 高就是 800）：
        // 也按没用上算，不报一个不认的数出去。
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 1.2, width: 10, height: 4000))
        let noWholeNumber = InterfaceSizing.resolve(
            .physicalWidth(millimeters: 1.2), width: 10, height: 4000)
        XCTAssertEqual(noWholeNumber.rejectedPhysicalWidthMM, 1.2)
        XCTAssertEqual(noWholeNumber.physicalWidthMM, 200, "这种屏上自动也算不出手机认的数，报一直以来的 200")
        XCTAssertNil(
            InterfaceSizing.resolve(nil, width: 1920, height: 1080).rejectedPhysicalWidthMM,
            "自动没有「被拒」这回事")
    }

    /// 宽在范围里、折出来的高不在，也不行：手机看的是宽和高两个数。
    func testTheHeightThatFollowsFromTheWidthMustBeAcceptableToo() {
        // 1904×672 的屏报 2 毫米宽，高只有 0.7 毫米。
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 2, width: 1904, height: 672))
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 3, width: 1904, height: 672))
        // 竖着的屏：宽 400、高 711，高超了。
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 400, width: 1080, height: 1920))
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 281, width: 1080, height: 1920))
        // 正好 1 毫米不算（要大于 1）：宽正好是 1 的（竖着的屏，高够）、高正好是 1 的，都不行。
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 1, width: 1080, height: 1920))
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 1.01, width: 1080, height: 1920))
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 2, width: 2000, height: 1000))
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 2.02, width: 2000, height: 1000))
        // 高正好 500 的认。
        XCTAssertTrue(InterfaceSizing.accepts(physicalWidthMM: 250, width: 1000, height: 2000))
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 250.1, width: 1000, height: 2000))
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 200, width: 0, height: 1080), "没有像素不算")
        XCTAssertFalse(InterfaceSizing.accepts(physicalWidthMM: 200, width: 1920, height: 0))
        let rejected = InterfaceSizing.resolve(.physicalWidth(millimeters: 2), width: 1904, height: 672)
        XCTAssertEqual([rejected.physicalWidthMM, rejected.rejectedPhysicalWidthMM], [358, 2], "按自动报")
        XCTAssertEqual(InterfaceSizing.maxPhysicalMM, 500)
    }

    /// 单独定高度时要过的那一条：物理宽高比和像素宽高比差在 1% 以内，不然手机会把像素当成不方的再拉一次。
    func testAPhysicalSizeMustKeepThePixelsSquareWithinOnePercent() {
        let tall = InterfaceSizing.squarePixelHeightMM(forWidthMM: 241.2, width: 1920, height: 1080)
        XCTAssertEqual(tall, 135.675, accuracy: 1e-9, "宽 × 像素高 ÷ 像素宽，不取整")
        XCTAssertTrue(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 241.2, physicalHeightMM: tall, width: 1920, height: 1080))
        // 一直以来报的 200×113（高取整到毫米）：差 0.44%，在里面。
        XCTAssertTrue(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 200, physicalHeightMM: 113, width: 1920, height: 1080))
        // 200×71 配 1904×672：差 0.58%，在里面；小屏取整之后会出去——40×14 配 1904×672 差 0.84% 还在，
        // 30×11 差 3.7% 就出去了。
        XCTAssertTrue(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 200, physicalHeightMM: 71, width: 1904, height: 672))
        XCTAssertFalse(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 30, physicalHeightMM: 11, width: 1904, height: 672))
        // 正好压在 1% 上的两头。
        XCTAssertTrue(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 100.9, physicalHeightMM: 100, width: 1000, height: 1000))
        XCTAssertFalse(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 101.1, physicalHeightMM: 100, width: 1000, height: 1000))
        XCTAssertFalse(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 98.9, physicalHeightMM: 100, width: 1000, height: 1000))
        XCTAssertFalse(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 200, physicalHeightMM: 0, width: 1920, height: 1080), "没有高不算")
        XCTAssertFalse(
            InterfaceSizing.keepsPixelsSquare(
                physicalWidthMM: 200, physicalHeightMM: 113, width: 0, height: 1080))
    }

    /// 算出来的结果自己会说缩了多少：画布正好等于像素才算不缩，差一个像素也不算。
    func testAResolutionSaysHowMuchThePhoneScales() {
        let blurry = InterfaceSizeResolution(physicalWidthMM: 200, canvasWidth: 1592, canvasHeight: 896)
        XCTAssertEqual(blurry.scale(toPixelWidth: 1920) ?? 0, 1.206, accuracy: 0.001, "真机日志里的那一种")
        XCTAssertFalse(blurry.isPixelExact(width: 1920, height: 1080))
        let exact = InterfaceSizeResolution(physicalWidthMM: 241, canvasWidth: 1920, canvasHeight: 1080)
        XCTAssertEqual(exact.scale(toPixelWidth: 1920), 1)
        XCTAssertTrue(exact.isPixelExact(width: 1920, height: 1080))
        let oneOff = InterfaceSizeResolution(physicalWidthMM: 241, canvasWidth: 1920, canvasHeight: 1079)
        XCTAssertFalse(oneOff.isPixelExact(width: 1920, height: 1080), "差一个像素也不算")
    }

    func testChoicesSurviveBeingStored() throws {
        let choices: [InterfaceSizeChoice] = [
            dense, sparse, .dotsPerInch(160.5), .physicalWidth(millimeters: 241.2),
        ]
        for choice in choices {
            let stored = try JSONEncoder().encode(choice)
            XCTAssertEqual(try JSONDecoder().decode(InterfaceSizeChoice.self, from: stored), choice)
        }
    }

    // MARK: 设置里以前全局的那一条

    /// 设置里不再有全局的「界面大小」（每台接收端各存各的「屏幕 DPI」）。旧版本存下的设置里带着那一项——
    /// 不管里面是认得的还是认不得的——照样读得过，别的项不受牵连；再存一次，那一项就没有了。
    func testSettingsStoredWithTheOldGlobalChoiceStillLoadAndTheChoiceIsDropped() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        let known = try decode(#"{"maxFrameRate": 30, "interfaceSize": {"dotsPerInch": {"_0": 120}}}"#)
        XCTAssertEqual(known.maxFrameRate, 30)
        let odd = try decode(#"{"maxFrameRate": 30, "sendsAudio": false, "interfaceSize": {"huge": {}}}"#)
        XCTAssertEqual(odd.maxFrameRate, 30)
        XCTAssertFalse(odd.sendsAudio)

        let store = InMemoryKeyValueStore()
        store.set(
            Data(#"{"maxFrameRate": 30, "interfaceSize": {"dotsPerInch": {"_0": 120}}}"#.utf8),
            forKey: "castlink.settings")
        let loaded = SettingsStore(store: store).load()
        XCTAssertEqual(loaded.maxFrameRate, 30)
        SettingsStore(store: store).save(loaded)
        let saved = try XCTUnwrap(store.data(forKey: "castlink.settings"))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertNil(fields["interfaceSize"], "再存一次就不带那一项了")
        XCTAssertEqual(fields["maxFrameRate"] as? Int, 30)
    }

    // MARK: 每台接收端存的那一份

    private let car = DiscoveredPeer(
        id: "192.168.43.77:10930", name: "宽屏车机", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
    private let page = DiscoveredPeer(id: "0.0.0.0:8080", name: "车机浏览器", sinkID: SinkID("browser.receiver"))

    func testEachReceiverKeepsItsOwnChoiceAndPixels() {
        let backing = InMemoryKeyValueStore()
        let store = InterfaceSizeStore(store: backing)
        XCTAssertNil(store.choice(for: car))
        XCTAssertTrue(store.all().isEmpty)

        XCTAssertTrue(store.setChoice(sparse, for: car))
        XCTAssertFalse(store.setChoice(sparse, for: car), "没变不重写")
        XCTAssertTrue(store.rememberPixels(width: 1904, height: 672, of: car))
        XCTAssertFalse(store.rememberPixels(width: 1904, height: 672, of: car))
        XCTAssertTrue(store.setChoice(.physicalWidth(millimeters: 241.2), for: page))

        // 另开一个读同一份存储的：存下来了。
        let reopened = InterfaceSizeStore(store: backing)
        XCTAssertEqual(reopened.choice(for: car), sparse)
        XCTAssertEqual(
            reopened.all(),
            [
                ReceiverInterfaceSize.key(for: car): ReceiverInterfaceSize(
                    choice: sparse, pixelWidth: 1904, pixelHeight: 672),
                ReceiverInterfaceSize.key(for: page): ReceiverInterfaceSize(
                    choice: .physicalWidth(millimeters: 241.2)),
            ])
        XCTAssertEqual(backing.keys, [InterfaceSizeStore.key])
    }

    /// 同一台车机换了地址还是它（按稳定身份记）；没有稳定身份的同一种协议共用一份；两种协议互不相干。
    func testReceiversAreKeyedByProtocolAndStableIdentity() {
        let store = InterfaceSizeStore(store: InMemoryKeyValueStore())
        store.setChoice(dense, for: car)
        let moved = DiscoveredPeer(
            id: "192.168.43.91:10930", name: "宽屏车机", sinkID: car.sinkID, identity: "HU-0001")
        XCTAssertEqual(store.choice(for: moved), dense)
        let another = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "别的车", sinkID: car.sinkID, identity: "HU-0002")
        XCTAssertNil(store.choice(for: another))

        store.setChoice(sparse, for: page)
        let sameKind = DiscoveredPeer(id: "10.0.0.2:8080", name: "另一个地址", sinkID: page.sinkID)
        XCTAssertEqual(store.choice(for: sameKind), sparse, "没有稳定身份：这一种协议共用一份")
        XCTAssertEqual(ReceiverInterfaceSize.key(for: page), "browser.receiver|")
        XCTAssertEqual(ReceiverInterfaceSize.key(for: car), "easyconn.reverse|HU-0001")
    }

    /// 改回跟随默认：这一台要是也没投过，就不再留着它；投过的留着像素。
    func testGoingBackToTheDefaultDropsAnEntryThatHoldsNothingElse() {
        let store = InterfaceSizeStore(store: InMemoryKeyValueStore())
        store.setChoice(dense, for: page)
        XCTAssertTrue(store.setChoice(nil, for: page))
        XCTAssertTrue(store.all().isEmpty)

        store.setChoice(dense, for: car)
        store.rememberPixels(width: 1904, height: 672, of: car)
        store.setChoice(nil, for: car)
        XCTAssertEqual(
            store.all(),
            [ReceiverInterfaceSize.key(for: car): ReceiverInterfaceSize(pixelWidth: 1904, pixelHeight: 672)])
    }

    func testOnlyTheMostRecentReceiversAreKeptAndADamagedArchiveCountsAsEmpty() {
        let backing = InMemoryKeyValueStore()
        let store = InterfaceSizeStore(store: backing)
        for index in 0..<(InterfaceSizeStore.maxEntries + 3) {
            let peer = DiscoveredPeer(
                id: "car-\(index)", name: "车", sinkID: car.sinkID, identity: "HU-\(index)")
            store.setChoice(dense, for: peer)
        }
        let kept = store.all()
        XCTAssertEqual(kept.count, InterfaceSizeStore.maxEntries)
        XCTAssertNil(kept["easyconn.reverse|HU-0"], "最早的那几台挤出去了")
        XCTAssertNotNil(kept["easyconn.reverse|HU-\(InterfaceSizeStore.maxEntries + 2)"])

        let damaged = InMemoryKeyValueStore([InterfaceSizeStore.key: Data("不是 JSON".utf8)])
        XCTAssertTrue(InterfaceSizeStore(store: damaged).all().isEmpty)
        XCTAssertTrue(InterfaceSizeStore(store: damaged).setChoice(sparse, for: car), "坏了的档可以重新写")
    }

    // MARK: 启动之前把毫米交给内容源的那一层

    /// 启动之前按这一次要的像素算出毫米交给内容源，而且是在 `start` 之前；车载界面那一类还记一笔。
    func testTheSourceIsToldTheWidthBeforeItStarts() async throws {
        let notes = RecordingNotes()
        let inner = DisplayRecordingSource(picturesLater: true)
        let sized = SizedSource(
            inner: inner, choice: .physicalWidth(millimeters: 241.2), number: 3, notes: notes)
        _ = try await sized.start(prefer: fullHD, env: env)
        // 直接填的 241.2 取成整数 241 再交（手机只认整数）；画布不说。
        XCTAssertEqual(inner.displaysAtEachStart, [[SourceDisplay(physicalWidthMM: 241)]])
        let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual(
            note.fields.map { "\($0.name)=\($0.value)" },
            ["n=3", "pixels=1920x1080", "choice=custom", "mm=241", "canvas=unknown", "scale=unknown"])
    }

    /// 算法单独定了高度、算得出画布的时候（实测的表出来之后）：高度一起交给内容源，记的那一笔里有高、
    /// 有画布、有缩放倍数。
    func testAHeightAndACanvasFromTheAlgorithmArePassedOnAndNoted() async throws {
        let notes = RecordingNotes()
        let inner = DisplayRecordingSource(picturesLater: true)
        var sized = SizedSource(inner: inner, choice: sparse, number: 5, notes: notes)
        let asked = AsyncStream<String>.makeStream()
        sized.resolve = { choice, width, height in
            asked.continuation.yield("\(String(describing: choice)) \(width)x\(height)")
            return InterfaceSizeResolution(
                physicalWidthMM: 361.6, physicalHeightMM: 203.4, canvasWidth: 1592, canvasHeight: 896)
        }
        _ = try await sized.start(prefer: fullHD, env: env)
        var questions = asked.stream.makeAsyncIterator()
        let question = await questions.next()
        XCTAssertEqual(
            question, "Optional(CastLinkPorts.InterfaceSizeChoice.dotsPerInch(135.0)) 1920x1080",
            "按这一次要的像素问")
        XCTAssertEqual(
            inner.displaysAtEachStart, [[SourceDisplay(physicalWidthMM: 361.6, physicalHeightMM: 203.4)]])
        let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual(
            note.fields.map { "\($0.name)=\($0.value)" },
            [
                "n=5", "pixels=1920x1080", "choice=dpi", "dpi=135", "mm=361.6", "mmHigh=203.4",
                "canvas=1592x896", "scale=1.206",
            ])
    }

    /// 中途换格式：先按新的像素把毫米算好交过去，再让内容源换（以前直接转，换得了格式的
    /// 源会拿着旧像素算的毫米接着用）。换成了记一笔，写的是新像素。
    func testAFormatChangeMidCastGivesTheSourceTheWidthForTheNewPixelsFirst() async throws {
        let notes = RecordingNotes()
        let inner = DisplayRecordingSource(picturesLater: true)
        var sized = SizedSource(inner: inner, choice: sparse, number: 6, notes: notes)
        // 毫米跟着像素走的一个假算法：宽的八分之一。
        sized.resolve = { _, width, _ in InterfaceSizeResolution(physicalWidthMM: Double(width) / 8) }
        _ = try await sized.start(prefer: fullHD, env: env)
        let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)

        let followed = await sized.reformat(to: wide)

        XCTAssertTrue(followed)
        XCTAssertEqual(inner.reformatted, [wide])
        XCTAssertEqual(
            inner.displaysAtEachReformat,
            [[SourceDisplay(physicalWidthMM: 240), SourceDisplay(physicalWidthMM: 292)]],
            "内容源被叫去换格式的那一刻，新像素的毫米已经给了")
        XCTAssertEqual(
            notes.notes(about: "cast.interface.size").map { [$0["n"], $0["pixels"], $0["mm"]] },
            [["6", "1920x1080", "240"], ["6", "2336x816", "292"]])
    }

    /// 内容源中途换不了格式（车载界面现在就是）：照实答换不了，不记——控制器会按新格式重新开始，那时再记。
    func testAFormatChangeTheSourceCannotFollowIsNotNoted() async throws {
        let notes = RecordingNotes()
        let inner = DisplayRecordingSource(picturesLater: true, followsReformat: false)
        let sized = SizedSource(inner: inner, choice: nil, number: 6, notes: notes)
        _ = try await sized.start(prefer: fullHD, env: env)
        let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)

        let followed = await sized.reformat(to: wide)

        XCTAssertFalse(followed)
        XCTAssertEqual(inner.reformatted, [wide], "还是问过它")
        XCTAssertEqual(notes.notes(about: "cast.interface.size").count, 1, "只有启动的那一笔")
    }

    /// 直接填的毫米没用上：按没选过的报（1920×1080 上是 241×136，画布就是像素），记的那一笔里写着被拒的是
    /// 哪个数（不然扫毫米时表会读错）。
    func testARejectedWidthIsWrittenIntoTheNote() async throws {
        for (bad, written) in [(501.0, "501"), (0.5, "0.5"), (Double.nan, "nan"), (Double.infinity, "inf")] {
            let notes = RecordingNotes()
            let inner = DisplayRecordingSource(picturesLater: true)
            let sized = SizedSource(
                inner: inner, choice: .physicalWidth(millimeters: bad), number: 4, notes: notes)
            _ = try await sized.start(prefer: fullHD, env: env)
            XCTAssertEqual(
                inner.displays, [SourceDisplay(physicalWidthMM: 241, physicalHeightMM: 136)], "\(bad)")
            let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
            XCTAssertEqual(
                note.fields.map { "\($0.name)=\($0.value)" },
                [
                    "n=4", "pixels=1920x1080", "choice=custom", "mm=241", "mmHigh=136", "rejected=\(written)",
                    "canvas=1920x1080", "scale=1.000",
                ])
        }
    }

    func testTheNoteNamesTheChoiceAndWritesWholeMillimetresWithoutAFraction() async throws {
        do {
            let notes = RecordingNotes()
            let sized = SizedSource(
                inner: DisplayRecordingSource(picturesLater: true), choice: nil, number: 1, notes: notes)
            _ = try await sized.start(prefer: fullHD, env: env)
            let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
            XCTAssertEqual(
                [note["choice"], note["mm"], note["mmHigh"], note["canvas"], note["scale"]],
                ["default", "241", "136", "1920x1080", "1.000"])
            XCTAssertNil(note["rejected"])
        }
        // 算法没有单独定高度的像素（很扁的屏，2000×50）：高不写，画布写不知道。
        let notes = RecordingNotes()
        let sized = SizedSource(
            inner: DisplayRecordingSource(picturesLater: true), choice: nil, number: 2, notes: notes)
        let flat = NegotiatedFormat(width: 2000, height: 50, fps: 60, videoCodec: .h264, hasAudio: false)
        _ = try await sized.start(prefer: flat, env: env)
        let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual([note["mm"], note["canvas"], note["scale"]], ["376", "unknown", "unknown"])
        XCTAssertNil(note["mmHigh"], "高没有单独定，不写")
        XCTAssertNil(note["dpi"], "没配密度，不写")
        XCTAssertNil(note["rejectedDpi"])
    }

    /// 配了每英寸像素数：记下配的那个数（`dpi=`），`mm` 是按这一次的像素折的；这块屏上用不上时多一项
    /// `rejectedDpi=`（那时没有 `dpi=`），`mm` 是按「自动」报的。
    func testTheNoteCarriesTheDensityThatWasSetAndSaysWhenItCouldNotBeUsed() async throws {
        let car = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false)
        func fields(_ density: Double, _ format: NegotiatedFormat) async throws -> [String] {
            let notes = RecordingNotes()
            let inner = DisplayRecordingSource(picturesLater: true)
            let sized = SizedSource(inner: inner, choice: .dotsPerInch(density), number: 3, notes: notes)
            _ = try await sized.start(prefer: format, env: env)
            let note = try XCTUnwrap(notes.notes(about: "cast.interface.size").first)
            return note.fields.map { "\($0.name)=\($0.value)" }
        }
        let used = try await fields(160, car)
        XCTAssertEqual(
            used,
            [
                "n=3", "pixels=1904x672", "choice=dpi", "dpi=160", "mm=302", "mmHigh=107", "canvas=unknown",
                "scale=unknown",
            ])
        let automatic = try await fields(135, car)
        XCTAssertEqual(
            automatic,
            [
                "n=3", "pixels=1904x672", "choice=dpi", "dpi=135", "mm=358", "mmHigh=126", "canvas=1904x672",
                "scale=1.000",
            ], "折出来正好是自动的那个毫米：画布也知道")
        let fractional = try await fields(134.5, car)
        XCTAssertEqual(Array(fractional[2...4]), ["choice=dpi", "dpi=134.5", "mm=360"])
        let refused = try await fields(60, car)
        XCTAssertEqual(
            refused,
            [
                "n=3", "pixels=1904x672", "choice=dpi", "rejectedDpi=60", "mm=358", "mmHigh=126",
                "canvas=1904x672", "scale=1.000",
            ])
        // 交给内容源的就是折出来的那一对毫米。
        let inner = DisplayRecordingSource(picturesLater: true)
        let sized = SizedSource(inner: inner, choice: .dotsPerInch(160), number: 3, notes: nil)
        _ = try await sized.start(prefer: car, env: env)
        XCTAssertEqual(inner.displays, [SourceDisplay(physicalWidthMM: 302, physicalHeightMM: 107)])
    }

    /// 不是车载界面那一类的内容源（画面不是手机画的）：毫米照给（它不理会），但不记这一笔。
    func testOtherKindsOfSourceGetNoNote() async throws {
        let notes = RecordingNotes()
        let inner = DisplayRecordingSource(picturesLater: false)
        let sized = SizedSource(inner: inner, choice: nil, number: 1, notes: notes)
        _ = try await sized.start(prefer: fullHD, env: env)
        XCTAssertEqual(inner.displays, [SourceDisplay(physicalWidthMM: 241, physicalHeightMM: 136)])
        XCTAssertEqual(notes.notes(about: "cast.interface.size").count, 0)
    }

    /// 别的一律原样转给里面那个源。
    func testEverythingElseGoesStraightThrough() async throws {
        let inner = DisplayRecordingSource(picturesLater: true)
        let sized = SizedSource(inner: inner, choice: nil, number: 1, notes: nil)
        XCTAssertEqual(sized.id, inner.id)
        XCTAssertEqual(sized.capabilities, inner.capabilities)
        await sized.inject(.keyframeRequest)
        _ = await sized.reformat(to: fullHD)
        sized.observeActivity { _ in }
        sized.useDisplay(SourceDisplay(physicalWidthMM: 300))
        let before = await sized.endingBeforeFirstPicture()
        let after = await sized.endingAfterPicture()
        var wanted: [MicrophoneRequest?] = []
        for await request in sized.microphoneRequests() { wanted.append(request) }
        let block = MicrophoneAudio(sampleRate: 16000, pcm: Data(repeating: 5, count: 640))
        sized.deliverMicrophoneAudio(block)
        XCTAssertEqual(wanted, [MicrophoneRequest(sampleRate: 16000)], "要不要麦克风问的是里面那个源")
        XCTAssertEqual(inner.microphoneAudio, [block], "麦克风的声音交给里面那个源")
        await sized.setReceiverHoldsAudio(true)
        await sized.setReceiverHoldsAudio(false)
        XCTAssertEqual(inner.receiverHolds, [true, false], "声音归不归接收端别的音源，告诉里面那个源")
        var reclaims = 0
        for await _ in await sized.audioReclaims() { reclaims += 1 }
        XCTAssertEqual(reclaims, 1, "对端把声音要回去了没有，听里面那个源的")
        await sized.stop()
        XCTAssertEqual(inner.injected, [.keyframeRequest])
        XCTAssertEqual(inner.reformatted, [fullHD])
        XCTAssertTrue(inner.hasListener)
        XCTAssertEqual(
            inner.displays,
            [
                SourceDisplay(physicalWidthMM: 241, physicalHeightMM: 136),
                SourceDisplay(physicalWidthMM: 300),
            ],
            "换格式之前给的那一份，加上原样转的这一份")
        XCTAssertEqual(before, .phoneDidNotConnect)
        XCTAssertEqual(after, .phoneDidNotReturn)
        XCTAssertEqual(inner.stopCount, 1)
    }
}
