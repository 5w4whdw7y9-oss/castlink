import Foundation
import VideoFraming
import XCTest

@testable import EasyConnProtocol

/// 发给车机之前把一帧画面整理成它要的样子（`EasyConnMirrorVideo.prepare`）。
///
/// 视频连接的首帧必须以 4 字节起始码 + 序列参数集打头，前面不能垫其它单元，
/// 否则接收端会拒收首帧导致持续黑屏。
final class EasyConnMirrorVideoTests: XCTestCase {
    private typealias Video = EasyConnMirrorVideo
    private typealias Sets = EasyConnMirrorVideo.ParameterSets
    private typealias Prepared = EasyConnMirrorVideo.Prepared

    private let sps = Data([0x67, 66, 0xC0, 0x1E, 0xAA])
    private let spsHigh = Data([0x67, 100, 0x00, 0x1F, 0xBB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let ppsOther = Data([0x68, 0xEE, 0x06])
    private let idr = Data([0x65, 0x88, 0x84])
    private let slice = Data([0x41, 0x9A, 0x01])
    private let delimiter = Data([0x09, 0xF0])
    private let supplemental = Data([0x06, 0x05, 0x01, 0x80])
    private let filler = Data([0x0C, 0xFF, 0x80])

    /// 一个访问单元：各单元前面各一个起始码。
    private func unit(_ units: [Data], startCode: [UInt8] = [0, 0, 0, 1]) -> Data {
        units.reduce(into: Data()) { $0 += Data(startCode) + $1 }
    }

    private var remembered: Sets { Sets(sequence: [sps], picture: [pps]) }

    // MARK: - 本来就合规矩的

    /// 参数集打头、图像参数集紧随的关键帧：一字节不差，和以前的整理结果一样。
    func testAKeyframeAlreadyLedByItsParameterSetsIsUnchanged() {
        let frame = unit([sps, pps, idr])
        let prepared = Video.prepare(annexB: frame, keyframe: true, remembered: nil)
        XCTAssertEqual(
            prepared, Prepared(frame: frame, parameterSets: remembered, problem: nil, slice: .intra))
        XCTAssertEqual(prepared.frame, Video.wireFrame(annexB: frame))
    }

    /// 定界符、增强信息去掉，3 字节起始码换成 4 字节的。
    func testDelimitersAndSupplementalUnitsAreStrippedAndStartCodesWidened() {
        let frame = unit([delimiter, sps, pps, supplemental, idr], startCode: [0, 0, 1])
        let prepared = Video.prepare(annexB: frame, keyframe: true, remembered: nil)
        XCTAssertEqual(prepared.frame, unit([sps, pps, idr]))
        XCTAssertNil(prepared.problem)
    }

    /// 源没说是关键帧的帧不按关键帧整理：单元照原来的先后——哪怕里面是即时刷新图像、哪怕参数集不在
    /// 最前面。里面带的参数集照样记下。
    func testFramesTheSourceDoesNotCallKeyframesKeepTheirUnitsInOrder() {
        let prepared = Video.prepare(
            annexB: unit([delimiter, slice]), keyframe: false, remembered: remembered)
        XCTAssertEqual(
            prepared,
            Prepared(frame: unit([slice]), parameterSets: remembered, problem: nil, slice: .predicted))
        let bare = Video.prepare(annexB: unit([slice]), keyframe: false, remembered: nil)
        XCTAssertEqual(
            bare, Prepared(frame: unit([slice]), parameterSets: nil, problem: nil, slice: .predicted))

        let refresh = Video.prepare(annexB: unit([idr]), keyframe: false, remembered: remembered)
        XCTAssertEqual(refresh.frame, unit([idr]), "不补参数集")
        XCTAssertNil(Video.prepare(annexB: unit([idr]), keyframe: false, remembered: nil).problem)
        let outOfOrder = Video.prepare(annexB: unit([idr, sps, pps]), keyframe: false, remembered: nil)
        XCTAssertEqual(outOfOrder.frame, unit([idr, sps, pps]), "不挪")
        XCTAssertEqual(outOfOrder.parameterSets, remembered)
    }

    // MARK: - 关键帧自己没带参数集

    /// 有的源只在开头单独交一次参数集，之后的关键帧不带：用记着的补在前面。
    func testAKeyframeWithoutParameterSetsGetsTheRememberedOnes() {
        let prepared = Video.prepare(annexB: unit([idr]), keyframe: true, remembered: remembered)
        XCTAssertEqual(
            prepared,
            Prepared(frame: unit([sps, pps, idr]), parameterSets: remembered, problem: nil, slice: .intra))
    }

    /// 没有可补的：帧照原样（和以前一样发出去），说明原因。
    func testWithNothingRememberedABareKeyframeGoesOutAsItIsWithTheReason() {
        let prepared = Video.prepare(annexB: unit([delimiter, idr]), keyframe: true, remembered: nil)
        XCTAssertEqual(
            prepared,
            Prepared(frame: unit([idr]), parameterSets: nil, problem: .noParameterSets, slice: .intra))
        // 只记着图像参数集、没有序列参数集，也补不了。
        let onlyPicture = Sets(sequence: [], picture: [pps])
        let half = Video.prepare(annexB: unit([idr]), keyframe: true, remembered: onlyPicture)
        XCTAssertEqual(
            half,
            Prepared(frame: unit([idr]), parameterSets: onlyPicture, problem: .noParameterSets, slice: .intra)
        )
    }

    /// 只有参数集、没有画面的一帧（源单独交的那些，开头有、流中途也有）：字节照原样，参数集记下，并且标出
    /// 「只有参数集」——源说它是不是关键帧都一样。带着画面的、认不出是什么单元的，都不标。
    func testAFrameOfParameterSetsAloneIsRememberedAndMarkedAsHavingNoPicture() {
        for keyframe in [true, false] {
            let prepared = Video.prepare(annexB: unit([sps, pps]), keyframe: keyframe, remembered: nil)
            XCTAssertEqual(
                prepared,
                Prepared(
                    frame: unit([sps, pps]), parameterSets: remembered, problem: nil, parameterSetsOnly: true)
            )
            // 前后夹着定界符、增强信息的也算：去掉它们之后只剩参数集。
            let wrapped = Video.prepare(
                annexB: unit([delimiter, sps, pps, supplemental]), keyframe: keyframe, remembered: nil)
            XCTAssertTrue(wrapped.parameterSetsOnly)
            XCTAssertEqual(wrapped.frame, unit([sps, pps]))
        }
        XCTAssertFalse(
            Video.prepare(annexB: unit([sps, pps, idr]), keyframe: true, remembered: nil).parameterSetsOnly)
        XCTAssertFalse(
            Video.prepare(annexB: unit([slice]), keyframe: false, remembered: nil).parameterSetsOnly)
        XCTAssertFalse(
            Video.prepare(annexB: unit([sps, filler]), keyframe: true, remembered: nil).parameterSetsOnly)
        XCTAssertFalse(
            Video.prepare(annexB: unit([delimiter]), keyframe: false, remembered: nil).parameterSetsOnly,
            "去掉定界符之后什么都不剩：是空帧，不是「只有参数集」")
        XCTAssertFalse(
            Video.prepare(annexB: Data([1, 2, 3]), keyframe: true, remembered: nil).parameterSetsOnly,
            "解不出单元的数据原样交回，不猜")
        // 只来了其中一种也一样；另一种沿用记着的。
        let onlyPicture = Video.prepare(annexB: unit([ppsOther]), keyframe: true, remembered: remembered)
        XCTAssertEqual(
            onlyPicture,
            Prepared(
                frame: unit([ppsOther]), parameterSets: Sets(sequence: [sps], picture: [ppsOther]),
                problem: nil, parameterSetsOnly: true))
    }

    /// 关键帧只带了一种参数集：另一种用记着的；带了的那一种以帧里的为准，并且从此记新的。
    func testAKeyframeWithOneKindOfParameterSetTakesTheOtherFromMemory() {
        let newSequence = Video.prepare(annexB: unit([spsHigh, idr]), keyframe: true, remembered: remembered)
        XCTAssertEqual(newSequence.frame, unit([spsHigh, pps, idr]))
        XCTAssertEqual(newSequence.parameterSets, Sets(sequence: [spsHigh], picture: [pps]))

        let newPicture = Video.prepare(annexB: unit([ppsOther, idr]), keyframe: true, remembered: remembered)
        XCTAssertEqual(newPicture.frame, unit([sps, ppsOther, idr]))
        XCTAssertEqual(newPicture.parameterSets, Sets(sequence: [sps], picture: [ppsOther]))

        // 带了序列参数集、哪里都没有图像参数集：序列参数集照样打头（车机的首帧校验只看它）。
        let noPicture = Video.prepare(annexB: unit([idr, sps]), keyframe: true, remembered: nil)
        XCTAssertEqual(noPicture.frame, unit([sps, idr]))
        XCTAssertNil(noPicture.problem)
    }

    /// 帧里带着新的参数集：发的是新的，记着的换成新的。
    func testNewerParameterSetsReplaceTheRememberedOnes() {
        let prepared = Video.prepare(
            annexB: unit([spsHigh, ppsOther, idr]), keyframe: true, remembered: remembered)
        XCTAssertEqual(prepared.frame, unit([spsHigh, ppsOther, idr]))
        XCTAssertEqual(prepared.parameterSets, Sets(sequence: [spsHigh], picture: [ppsOther]))
    }

    // MARK: - 参数集不在最前面

    /// 参数集挪到最前面（序列的在前、图像的在后），其余单元先后不变。
    func testParameterSetsBehindOtherUnitsMoveToTheFront() {
        let expected = unit([sps, pps, idr])
        for order in [[idr, sps, pps], [pps, sps, idr], [sps, idr, pps], [pps, idr, sps]] {
            let prepared = Video.prepare(annexB: unit(order), keyframe: true, remembered: nil)
            XCTAssertEqual(prepared.frame, expected, "\(order.map { $0.first ?? 0 })")
            XCTAssertNil(prepared.problem)
        }
        let withFiller = Video.prepare(
            annexB: unit([filler, sps, pps, idr, slice]), keyframe: true, remembered: nil)
        XCTAssertEqual(withFiller.frame, unit([sps, pps, filler, idr, slice]))
    }

    /// 一帧里有不止一组参数集、互相穿插着：序列参数集全排在图像参数集前面（每个图像参数集引用的序列
    /// 参数集都已经在它前面了），各自的先后不变。
    func testSeveralParameterSetsAreGroupedSequenceFirst() {
        let frame = unit([sps, pps, spsHigh, ppsOther, idr])
        let prepared = Video.prepare(annexB: frame, keyframe: true, remembered: nil)
        XCTAssertEqual(prepared.frame, unit([sps, spsHigh, pps, ppsOther, idr]))
        XCTAssertEqual(prepared.parameterSets, Sets(sequence: [sps, spsHigh], picture: [pps, ppsOther]))
        XCTAssertNil(prepared.problem)
    }

    // MARK: - 什么算关键帧

    /// 源说是关键帧、里面是普通的片（不是即时刷新图像）：同样要参数集打头。
    func testAFrameTheSourceCallsAKeyframeGetsParameterSetsEvenWithOrdinarySlices() {
        let prepared = Video.prepare(annexB: unit([slice]), keyframe: true, remembered: remembered)
        XCTAssertEqual(prepared.frame, unit([sps, pps, slice]))
    }

    /// 源说是关键帧、里面却没有画面单元也没有参数集（认不出是什么）：不动它。
    func testAKeyframeWithoutAnyPictureUnitIsLeftAlone() {
        let prepared = Video.prepare(annexB: unit([filler]), keyframe: true, remembered: nil)
        XCTAssertEqual(prepared, Prepared(frame: unit([filler]), parameterSets: nil, problem: nil))
    }

    // MARK: - 档次

    /// 车机的解码器只认 66 / 77 / 100 / 110 / 122 / 144：别的档次的关键帧照常整理，说明是哪一个。
    func testAProfileTheCarDoesNotKnowIsReported() {
        XCTAssertEqual(Video.acceptedProfiles, [66, 77, 100, 110, 122, 144])
        for profile in 0...255 {
            let sequence = Data([0x67, UInt8(profile), 0x00, 0x1E, 0x55])
            let prepared = Video.prepare(annexB: unit([sequence, pps, idr]), keyframe: true, remembered: nil)
            XCTAssertEqual(prepared.frame, unit([sequence, pps, idr]), "档次 \(profile)")
            if Video.acceptedProfiles.contains(profile) {
                XCTAssertNil(prepared.problem, "档次 \(profile)")
            } else {
                XCTAssertEqual(prepared.problem, .unsupportedProfile(profile), "档次 \(profile)")
            }
            // 认不认得，这组参数集都记下：它就是源现在出的。
            XCTAssertEqual(prepared.parameterSets, Sets(sequence: [sequence], picture: [pps]))
        }
        // 补上去的参数集同样要过这一关。
        let oddSequence = Data([0x67, 88, 0, 30, 1])
        let odd = Sets(sequence: [oddSequence], picture: [pps])
        XCTAssertEqual(
            Video.prepare(annexB: unit([idr]), keyframe: true, remembered: odd),
            Prepared(
                frame: unit([oddSequence, pps, idr]), parameterSets: odd, problem: .unsupportedProfile(88),
                slice: .intra))
        // 短到没有档次那个字节的序列参数集。
        let stub = Video.prepare(annexB: unit([Data([0x67]), pps, idr]), keyframe: true, remembered: nil)
        XCTAssertEqual(stub.problem, .unsupportedProfile(-1))
    }

    // MARK: - 给诊断用的码流事实

    private func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }

    private func facts(_ sequence: Data) -> [String] {
        Video.streamFacts(sequenceParameterSet: sequence).map { "\($0.key)=\($0.value)" }
    }

    /// 码流自己说的几样，从序列参数集里读。两份真编码器的参数集（1904×672），期望值由另写的一份参照
    /// 实现算出：苹果硬件编码器的没有声明「不重排」，显示顺序的编码方式是 0；x264 的声明了重排 0 帧，
    /// 编码方式是 2。
    func testStreamFactsAreReadFromTheSequenceParameterSet() {
        XCTAssertEqual(
            facts(bytes("274d0020898b280ee0ab6001818002ee0000bb82f7be0a")),
            ["profile=77", "level=32", "size=1904x672", "pocType=0", "refFrames=4", "reorder=undeclared"])
        XCTAssertEqual(
            facts(bytes("27640020ac1316501dc156c003030005dc00017705ef7c14")),
            ["profile=100", "level=32", "size=1904x672", "pocType=0", "refFrames=4", "reorder=undeclared"])
        XCTAssertEqual(
            facts(bytes("6742c020da01dc156840000003004000000f03c60ca8")),
            ["profile=66", "level=32", "size=1904x672", "pocType=2", "refFrames=1", "reorder=0"])
        // 读不出来的：只说读不出来和档次那个字节。
        XCTAssertEqual(facts(Data([0x67, 88, 0, 30, 1])), ["parse=failed", "profile=88"])
        XCTAssertEqual(facts(Data([0x67])), ["parse=failed", "profile=none"])
    }

    /// 每一帧第一个画面单元是哪一种片（片头的第二个字段）。没有画面单元的帧没有。
    func testTheKindOfTheFirstPictureUnitIsReported() {
        // 片头开头的比特：`first_mb_in_slice` = 0（一位 1），接着是 `slice_type`。
        let predictedSlice = Data([0x41, 0x9A, 0x01])  // slice_type 5
        let bidirectional = Data([0x41, 0xA0, 0x01])  // slice_type 1
        let bidirectionalAll = Data([0x01, 0x9C, 0x01])  // slice_type 6
        let intraSlice = Data([0x41, 0xB0, 0x01])  // slice_type 2
        func kind(_ units: [Data], keyframe: Bool = false) -> Video.SliceKind? {
            Video.prepare(annexB: unit(units), keyframe: keyframe, remembered: remembered).slice
        }
        XCTAssertEqual(kind([predictedSlice]), .predicted)
        XCTAssertEqual(kind([bidirectional]), .bidirectional)
        XCTAssertEqual(kind([bidirectionalAll]), .bidirectional)
        XCTAssertEqual(kind([intraSlice]), .intra)
        XCTAssertEqual(kind([sps, pps, idr], keyframe: true), .intra, "即时刷新图像：slice_type 7")
        XCTAssertEqual(kind([delimiter, bidirectional, predictedSlice]), .bidirectional, "看第一个画面单元")
        XCTAssertNil(kind([sps, pps], keyframe: true))
        XCTAssertNil(kind([filler]))
        XCTAssertNil(kind([Data([0x41])]), "短到没有片头")
    }

    // MARK: - 不是 Annex-B 的数据

    /// 解不出单元的数据原样返回（交给上层和车机去判，和以前一样）。
    func testDataThatIsNotAnnexBIsPassedThrough() {
        let junk = Data([1, 2, 3])
        for keyframe in [true, false] {
            let prepared = Video.prepare(annexB: junk, keyframe: keyframe, remembered: remembered)
            XCTAssertEqual(prepared, Prepared(frame: junk, parameterSets: remembered, problem: nil))
        }
        XCTAssertEqual(Video.prepare(annexB: Data(), keyframe: true, remembered: nil).frame, Data())
    }

    /// 随机拼出来的访问单元（各种单元随机排）：整理得成的关键帧，一定是 4 字节起始码 + 序列参数集
    /// 打头；定界符和增强信息一个不留；画面单元一个不少、先后不变。
    func testWhateverTheOrderOfUnitsAKeyframeThatGoesOutIsLedByTheSequenceParameterSet() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            var units: [Data] = []
            for _ in 0..<Int.random(in: 1...7, using: &rng) {
                let type = UInt8.random(in: 1...12, using: &rng)
                // 载荷里不放 0：不会凑出起始码。序列参数集的第二个字节是档次，取车机认得的。
                var payload = (0..<Int.random(in: 1...5, using: &rng)).map { _ in
                    UInt8.random(in: 1...255, using: &rng)
                }
                if type == 7 { payload[0] = 66 }
                units.append(Data([0x60 | type] + payload))
            }
            let bytes = units.reduce(into: Data()) {
                $0 += Data(Bool.random(using: &rng) ? [0, 0, 0, 1] : [0, 0, 1]) + $1
            }
            let keyframe = Bool.random(using: &rng)
            let memory = Bool.random(using: &rng) ? remembered : nil
            let prepared = Video.prepare(annexB: bytes, keyframe: keyframe, remembered: memory)
            let sent = split(prepared.frame)
            let pictures = units.filter { (1...5).contains($0[0] & 0x1F) }
            XCTAssertFalse(sent.contains { $0[0] & 0x1F == 9 || $0[0] & 0x1F == 6 }, "\(Array(bytes))")
            XCTAssertEqual(sent.filter { (1...5).contains($0[0] & 0x1F) }, pictures, "\(Array(bytes))")
            // 补不了参数集的关键帧会报出来；别的都整理得成。
            let hasSequence = units.contains { $0[0] & 0x1F == 7 } || memory != nil
            let uncompletable = keyframe && !pictures.isEmpty && !hasSequence
            XCTAssertEqual(prepared.problem, uncompletable ? .noParameterSets : nil, "\(Array(bytes))")
            if keyframe, !pictures.isEmpty, hasSequence {
                XCTAssertEqual(sent.first.map { $0[0] & 0x1F }, 7, "\(Array(bytes))")
                XCTAssertEqual(Array(prepared.frame.prefix(4)), [0, 0, 0, 1])
            }
        }
    }

    /// 把整理出来的线上帧按 4 字节起始码切回单元（用例里的载荷不含 0，不会切错）。
    private func split(_ frame: Data) -> [Data] {
        var units: [Data] = []
        var current: Data?
        var index = frame.startIndex
        while index < frame.endIndex {
            if index + 4 <= frame.endIndex, Array(frame[index..<index + 4]) == [0, 0, 0, 1] {
                if let current { units.append(current) }
                current = Data()
                index += 4
            } else {
                current?.append(frame[index])
                index += 1
            }
        }
        if let current { units.append(current) }
        return units
    }

    func testRandomBytesNeverCrash() {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            let bytes = Data(
                (0..<Int.random(in: 0...40, using: &rng)).map { _ in UInt8.random(in: 0...3, using: &rng) })
            _ = Video.prepare(annexB: bytes, keyframe: Bool.random(using: &rng), remembered: remembered)
        }
    }

    // MARK: - 不拷的那条路：结果和老老实实做的一样

    /// 老老实实的做法：把每个单元复制出来，挑、排，再一个一个接回去。`prepare` 现在只记各单元的位置，
    /// 已经是线上样子的帧原样交回去——结果必须和这个做法逐字节相同。
    private func straightforward(_ annexB: Data, keyframe: Bool, remembered: Sets?) -> Prepared {
        guard let all = try? AnnexB.units(in: annexB) else {
            return Prepared(frame: annexB, parameterSets: remembered, problem: nil)
        }
        var (kept, sequence, picture, rest) = ([Data](), [Data](), [Data](), [Data]())
        var hasPicture = false
        var kind: H264SliceKind?
        for unit in all {
            guard let first = unit.first else { continue }
            let type = first & 0x1F
            if type == 9 || type == 6 { continue }
            switch type {
            case 7: sequence.append(unit)
            case 8: picture.append(unit)
            default:
                if (1...5).contains(type) {
                    if !hasPicture { kind = H264SliceKind.of(unit) }
                    hasPicture = true
                }
                rest.append(unit)
            }
            kept.append(unit)
        }
        var known = remembered ?? Sets(sequence: [], picture: [])
        if !sequence.isEmpty { known.sequence = sequence }
        if !picture.isEmpty { known.picture = picture }
        let sets = known.sequence.isEmpty && known.picture.isEmpty ? nil : known
        func made(_ units: [Data], problem: Video.KeyframeProblem? = nil) -> Prepared {
            Prepared(
                frame: unit(units), parameterSets: sets, problem: problem, slice: kind,
                parameterSetsOnly: !kept.isEmpty
                    && kept.allSatisfy { [7, 8].contains(($0.first ?? 0) & 0x1F) })
        }
        guard keyframe, hasPicture else { return made(kept) }
        guard let lead = known.sequence.first else { return made(kept, problem: .noParameterSets) }
        let profile = lead.count > 1 ? Int(lead[lead.startIndex + 1]) : -1
        return made(
            known.sequence + known.picture + rest,
            problem: Video.acceptedProfiles.contains(profile) ? nil : .unsupportedProfile(profile))
    }

    /// 各种单元各种排法（最多四个）× 四种起始码写法 × 开头有没有多余的字节 × 末尾有没有孤零零的起始码 ×
    /// 是不是关键帧 × 以前记没记过参数集 × 数据的下标是不是从 0 起：每一种，`prepare` 的结果都和直接拼接的
    /// 参考实现一致。（末尾孤立起始码是专项反例：原样交回会多出那个起始码；它和单元数无关，四单元组合不再重复乘它以控耗时。）
    func testOnEveryShapeTheResultEqualsTheStraightforwardWay() {
        let alphabet = [delimiter, supplemental, sps, spsHigh, pps, idr, slice, filler]
        var orders: [[Data]] = alphabet.map { [$0] }
        var longer = orders
        for _ in 2...4 {
            longer = longer.flatMap { order in alphabet.map { order + [$0] } }
            orders += longer
        }
        let codes: [[[UInt8]]] = [
            [[0, 0, 0, 1]], [[0, 0, 1]], [[0, 0, 0, 1], [0, 0, 1]], [[0, 0, 1], [0, 0, 0, 1]],
        ]
        let leads: [[UInt8]] = [[], [0], [0xAB]]
        let tails: [[UInt8]] = [[], [0, 0, 1], [0, 0, 0, 1], [0]]
        var checked = 0
        var expectedChecks = 0
        for order in orders {
            let tails = order.count < 4 ? tails : [[]]
            expectedChecks += codes.count * leads.count * tails.count * 2 * 2 * 2
            for code in codes {
                var body = Data()
                for (index, one) in order.enumerated() { body += Data(code[index % code.count]) + one }
                for (lead, tail) in leads.flatMap({ lead in tails.map { (lead, $0) } }) {
                    let bytes = Data(lead) + body + Data(tail)
                    // 同样的字节，放在一块更大的数据中间（下标不从 0 起）。
                    let shifted = (Data([1, 2, 3]) + bytes)[3...]
                    for keyframe in [true, false] {
                        for memory in [nil, remembered] {
                            let expected = straightforward(bytes, keyframe: keyframe, remembered: memory)
                            for input in [bytes, shifted] {
                                let prepared = Video.prepare(
                                    annexB: input, keyframe: keyframe, remembered: memory)
                                checked += 1
                                guard prepared != expected else { continue }
                                return XCTFail(
                                    "关键帧 \(keyframe)、记过参数集 \(memory != nil)、下标从 \(input.startIndex) 起："
                                        + "\(Array(bytes)) 整理成了 \(Array(prepared.frame))（\(String(describing: prepared.problem))），"
                                        + "应当是 \(Array(expected.frame))（\(String(describing: expected.problem))）"
                                )
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, expectedChecks)
        XCTAssertEqual(checked, 617_472)
    }

    /// 已经是线上样子的帧（四字节起始码、没有要去掉的单元、关键帧的参数集已经打头）：交出去的就是进来的
    /// 那一份，一个字节不改。
    func testAFrameAlreadyInWireShapeComesBackAsItIs() {
        let key = unit([sps, pps, idr])
        let delta = unit([slice])
        XCTAssertEqual(Video.prepare(annexB: key, keyframe: true, remembered: nil).frame, key)
        XCTAssertEqual(Video.prepare(annexB: key, keyframe: true, remembered: remembered).frame, key)
        XCTAssertEqual(Video.prepare(annexB: delta, keyframe: false, remembered: remembered).frame, delta)
        // 交回去的数据下标从 0 起（后面的代码按这个写的），哪怕进来的是一块大数据中间的一段。
        let shifted = (Data([9, 9]) + delta)[2...]
        let prepared = Video.prepare(annexB: shifted, keyframe: false, remembered: nil)
        XCTAssertEqual(prepared.frame, delta)
        XCTAssertEqual(prepared.frame.startIndex, 0)
    }

    /// 记下来留给以后的帧用的参数集是各自独立的一小份，不是这一帧数据的一段：留一段的话，为了几十个字节
    /// 的参数集，整帧关键帧的内存会一直被占着，而且那一段的下标不从 0 起。
    func testRememberedParameterSetsAreTheirOwnCopies() {
        let prepared = Video.prepare(annexB: unit([sps, pps, idr]), keyframe: true, remembered: nil)
        let sets = try? XCTUnwrap(prepared.parameterSets)
        XCTAssertEqual(sets?.sequence, [sps])
        XCTAssertEqual(sets?.picture, [pps])
        XCTAssertEqual(
            (sets?.sequence ?? []).map(\.startIndex) + (sets?.picture ?? []).map(\.startIndex), [0, 0])
    }
}
