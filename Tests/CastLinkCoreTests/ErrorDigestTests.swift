import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPorts

/// 错误写进诊断时的样子：说得清是哪一类，带不出敏感内容。
final class ErrorDigestTests: XCTestCase {
    /// `NSData` 在苹果平台上不是 Sendable；这里只是拿它当一个值来写。
    private enum Sample: Error, @unchecked Sendable {
        case plain
        case counted(port: Int, inUse: Bool)
        case said(String)
        case carried(Data)
        case object(NSData)
        case nested(NegotiatedFormat)
        case listed([String])
        case mapped([String: Data])
        case grouped(Set<Int>)
        case maybe(String?)
        case wrapped(any Error)
        case deep(Level1)
    }

    private struct Level1 { let inner = Level2() }
    private struct Level2 { let inner = Level3() }
    private struct Level3 { let inside = "第四层里的字" }

    /// 自己写了说明的类型。
    private enum Described: Error, CustomStringConvertible {
        case missing
        case failed(String)

        var description: String {
            switch self {
            case .missing: return "身份文件没放好"
            case .failed(let why): return "没成：\(why)"
            }
        }
    }

    private struct Wrapped: Error {
        let step: Int
        let why: String
    }

    /// 一个拿着秘密的类：不是系统的错误对象。
    private final class Holder: Error, @unchecked Sendable {
        let secret = "hunter2-hunter2-hunter2"
    }

    // MARK: 系统的错误

    func testSystemErrorObjectsAreOnlyDomainAndCode() {
        let error = NSError(
            domain: "NSPOSIXErrorDomain", code: 61,
            userInfo: [
                NSLocalizedDescriptionKey: "连不上 /Users/someone/.mfi-cert/private.x963",
                "peer": "HTTP/1.1 403 Forbidden",
            ])
        XCTAssertEqual(ErrorDigest.of(error), "NSPOSIXErrorDomain#61", "说明和附带信息一个字都不带")
    }

    /// 包着系统错误对象的那几种结构体同样只有域和代码。
    func testTheStructsThatWrapSystemErrorsAreAlsoOnlyDomainAndCode() {
        XCTAssertEqual(
            ErrorDigest.of(CocoaError(.fileNoSuchFile)),
            "NSCocoaErrorDomain#\(CocoaError.Code.fileNoSuchFile.rawValue)")
        XCTAssertEqual(
            ErrorDigest.of(POSIXError(.ECONNREFUSED)),
            "NSPOSIXErrorDomain#\(POSIXErrorCode.ECONNREFUSED.rawValue)")
        XCTAssertEqual(
            ErrorDigest.of(URLError(.timedOut)), "NSURLErrorDomain#\(URLError.Code.timedOut.rawValue)")
    }

    func testDecodingErrorsSayOnlyWhichKind() {
        let context = DecodingError.Context(codingPath: [], debugDescription: "原始输入 {\"pin\": \"3939\"} 不对")
        XCTAssertEqual(ErrorDigest.of(DecodingError.dataCorrupted(context)), "DecodingError.dataCorrupted")
        let encoding = EncodingError.Context(codingPath: [], debugDescription: "值 3939 编不了")
        XCTAssertEqual(
            ErrorDigest.of(EncodingError.invalidValue(3939, encoding)), "EncodingError.invalidValue")
    }

    func testOtherClassInstancesAreOnlyNamed() {
        XCTAssertEqual(ErrorDigest.of(Holder()), "ErrorDigestTests.Holder", "不往类的实例里面看")
    }

    /// 错误里带着的错误，和最外面的一个规矩。
    func testErrorsCarriedInsideOtherErrorsFollowTheSameRules() {
        let system = NSError(
            domain: "NSPOSIXErrorDomain", code: 61, userInfo: [NSLocalizedDescriptionKey: "原文"])
        XCTAssertEqual(
            ErrorDigest.of(Sample.wrapped(system)), "ErrorDigestTests.Sample.wrapped(NSPOSIXErrorDomain#61)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.wrapped(CocoaError(.fileNoSuchFile))),
            "ErrorDigestTests.Sample.wrapped(NSCocoaErrorDomain#\(CocoaError.Code.fileNoSuchFile.rawValue))")
        let context = DecodingError.Context(codingPath: [], debugDescription: "原始输入 3939")
        XCTAssertEqual(
            ErrorDigest.of(Sample.wrapped(DecodingError.dataCorrupted(context))),
            "ErrorDigestTests.Sample.wrapped(DecodingError.dataCorrupted)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.wrapped(Holder())),
            "ErrorDigestTests.Sample.wrapped(ErrorDigestTests.Holder)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.wrapped(TransportError.refused)),
            "ErrorDigestTests.Sample.wrapped(TransportError.refused)")
    }

    // MARK: 我们自己的错误

    /// 好几个类型里都有叫 `Failure` / `Rejection` 的错误：名字带上外面的类型才分得出是谁的。模块名不带。
    func testTypesNestedInOtherTypesAreNamedWithTheirOuterTypes() {
        XCTAssertEqual(
            ErrorDigest.of(PCMConverter.Rejection.unsupported("不认这种排法")),
            "PCMConverter.Rejection.unsupported(不认这种排法)")
        XCTAssertEqual(ErrorDigest.of(TransportError.refused), "TransportError.refused", "最外面的类型：只有它自己")
        XCTAssertEqual(ErrorDigest.typeName(Sample.self), "ErrorDigestTests.Sample", "私有类型名字里夹着的那一段不要")
        XCTAssertEqual(ErrorDigest.typeName([Int].self), "Array<Int>", "泛型照短名写")
        XCTAssertEqual(ErrorDigest.typeName((Int, String).self), "(Int, String)")
        XCTAssertEqual(ErrorDigest.typeName(DecodingError.self), "DecodingError")
    }

    func testOurOwnErrorsSayTheTypeTheCaseAndThePlainFacts() {
        XCTAssertEqual(ErrorDigest.of(Sample.plain), "ErrorDigestTests.Sample.plain")
        XCTAssertEqual(ErrorDigest.of(TransportError.refused), "TransportError.refused")
        XCTAssertEqual(
            ErrorDigest.of(SinkConnectError.localPortUnavailable(port: 10922, inUse: true)),
            "SinkConnectError.localPortUnavailable(port: 10922, inUse: true)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.counted(port: 7000, inUse: false)),
            "ErrorDigestTests.Sample.counted(port: 7000, inUse: false)")
        XCTAssertEqual(
            ErrorDigest.of(ProtocolError.timedOut("等待业务通道反连")), "ProtocolError.timedOut(等待业务通道反连)",
            "代码里写下的原因留着：排查靠它")
        XCTAssertEqual(
            ErrorDigest.of(Wrapped(step: 3, why: "对端没有应答")), "ErrorDigestTests.Wrapped(step: 3, why: 对端没有应答)")
        XCTAssertEqual(ErrorDigest.of(Sample.maybe(nil)), "ErrorDigestTests.Sample.maybe(nil)")
        XCTAssertEqual(ErrorDigest.of(Sample.maybe("有")), "ErrorDigestTests.Sample.maybe(有)")
    }

    /// 类型自己写了说明：带东西的 case 照样写 case 名和带的东西；不带东西的 case 只拿得到那句说明。
    /// 读记录的人就是照这个写法查的。
    func testTypesWithTheirOwnDescriptionKeepTheCaseNameWhenThereIsAPayload() {
        XCTAssertEqual(
            ErrorDigest.of(Described.failed("transport.address_in_use")),
            "ErrorDigestTests.Described.failed(transport.address_in_use)")
        XCTAssertEqual(ErrorDigest.of(Described.missing), "ErrorDigestTests.Described.身份文件没放好")
    }

    func testNestingIsFollowedOnlyThreeLevelsDown() {
        XCTAssertEqual(
            ErrorDigest.of(Sample.deep(Level1())),
            "ErrorDigestTests.Sample.deep(ErrorDigestTests.Level1(inner: ErrorDigestTests.Level2("
                + "inner: ErrorDigestTests.Level3)))", "再往里只写类型名")
    }

    func testBytesCollectionsAndNestedValuesDoNotSpillTheirContents() {
        XCTAssertEqual(
            ErrorDigest.of(Sample.carried(Data(repeating: 0xab, count: 97))),
            "ErrorDigestTests.Sample.carried(<97 字节>)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.object(NSData(data: Data(repeating: 1, count: 32)))),
            "ErrorDigestTests.Sample.object(<32 字节>)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.listed(["a", "b", "c"])), "ErrorDigestTests.Sample.listed(<3 项>)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.mapped(["ltsk": Data(count: 32), "ltpk": Data(count: 32)])),
            "ErrorDigestTests.Sample.mapped(<2 项>)")
        XCTAssertEqual(
            ErrorDigest.of(Sample.grouped([1, 2, 3, 4])), "ErrorDigestTests.Sample.grouped(<4 项>)")
        let format = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true)
        XCTAssertEqual(
            ErrorDigest.of(Sample.nested(format)),
            "ErrorDigestTests.Sample.nested(NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: VideoCodec.h264, "
                + "hasAudio: true))")
    }

    /// 内容源那两种失败在诊断里的样子（`CastFailure.detail`、`cast.end` 的 `detail` 就是它）。
    func testContentSourceErrorsReadAsTheirCases() {
        XCTAssertEqual(
            ErrorDigest.of(ContentSourceError.endedBeforeFirstPicture),
            "ContentSourceError.endedBeforeFirstPicture")
        XCTAssertEqual(
            ErrorDigest.of(ContentSourceError.unavailable("没有导入证书")), "ContentSourceError.unavailable(没有导入证书)"
        )
    }

    // MARK: 文字

    func testOpaqueRunsInsideTextAreReplacedByTheirLength() {
        let key = String(repeating: "0123456789abcdef", count: 4)
        XCTAssertEqual(
            ErrorDigest.of(Sample.said("签名失败，私钥 \(key) 不对")),
            "ErrorDigestTests.Sample.said(签名失败，私钥 …(64) 不对)",
            "成串的十六进制：只留长度")
        let certificate = "MIIBkTCB+wIJAKHBfpegPjMCMA0GCSqGSIb3DQEBCwUA"
        XCTAssertEqual(
            ErrorDigest.text("证书 \(certificate) 读不了"), "证书 …(\(certificate.count)) 读不了", "Base64 样的一长串：只留长度")
        XCTAssertEqual(ErrorDigest.text("端口 10922 被占着，试了 3 次"), "端口 10922 被占着，试了 3 次", "短的数和词不动")
        XCTAssertEqual(ErrorDigest.text("0123456789abcde"), "0123456789abcde", "15 个十六进制字符还不算")
        XCTAssertEqual(ErrorDigest.text("0123456789abcdef"), "…(16)")
        XCTAssertEqual(
            ErrorDigest.text("没有 CoreAccessoriesTransport 这个类"), "没有 CoreAccessoriesTransport 这个类",
            "24 个纯字母是个长一点的标识符，不遮")
        XCTAssertEqual(ErrorDigest.text("abcdefghijklmnopqrstuvw1"), "…(24)", "24 个里带了数字：遮")
        XCTAssertEqual(ErrorDigest.text(String(repeating: "ab", count: 16) + "gh"), "…(34)", "32 个以上的纯字母也遮")
        let letters = String(repeating: "g", count: 31)
        XCTAssertEqual(ErrorDigest.text(letters), letters, "31 个纯字母还不算")
        XCTAssertEqual(ErrorDigest.text(letters + "h"), "…(32)")
    }

    /// 驼峰写的长名字不遮：记录里有 35 个字母的固定事件名，原来落盘时被抹成了 `…(35)`。
    func testALongCamelCaseNameIsNotMistakenForOpaqueData() {
        let event = "parameterSetsChangedWithoutKeyframe"
        XCTAssertEqual(event.count, 35)
        XCTAssertEqual(ErrorDigest.redacting("event=\(event) n=1"), "event=\(event) n=1")
        let longest = "abcdefghijklmnopAbcdefghijklmnopAbcdefghijklmnopAbcdefghijklmnop"
        XCTAssertEqual(longest.count, 64)
        XCTAssertEqual(ErrorDigest.text(longest), longest, "每段 16 个字母、一共 64 个：还算名字")
    }

    /// 上面那一条放开的只是「驼峰名字」这一种样子。别的 32 个以上的纯字母照遮。
    func testOtherLongLetterRunsAreStillMasked() {
        XCTAssertEqual(ErrorDigest.text(String(repeating: "ab", count: 16) + "gh"), "…(34)", "全是小写：一个词，不是驼峰")
        XCTAssertEqual(ErrorDigest.text("aBcDeFgHiJkLmNoPqRsTuVwXyZaBcDeFgHiJ"), "…(36)", "一个字母一段")
        XCTAssertEqual(ErrorDigest.text("ParameterSetsChangedWithoutKeyframeAgain"), "…(40)", "大写开头")
        XCTAssertEqual(ErrorDigest.text("parameterSETSChangedWithoutKeyframeAgain"), "…(40)", "连着的大写")
        XCTAssertEqual(ErrorDigest.text("parametersetschangedwithoutKeyframeAgain"), "…(40)", "头一段 27 个字母")
        XCTAssertEqual(ErrorDigest.text("parameterSetsChangedWithoutKeyframeX"), "…(36)", "最后一段只有一个字母")
        XCTAssertEqual(
            ErrorDigest.text("abcdefghijklmnopAbcdefghijklmnopAbcdefghijklmnopAbcdefghijklmnopAb"), "…(66)",
            "超过 64 个")
        XCTAssertEqual(ErrorDigest.text("deadBeefFaceCafeDeadBeefFaceCafeDead"), "…(36)", "全是十六进制字符：照十六进制遮")
        XCTAssertEqual(ErrorDigest.text("parameterSetsChangedWithoutKeyframe1"), "…(36)", "带数字：照 Base64 样遮")
        XCTAssertEqual(ErrorDigest.text("parameterSets_ChangedWithoutKeyframeAgain"), "…(41)", "带下划线又有大写")
    }

    /// 诊断里认原因靠的那些代号（小写的词用下划线连起来）再长也不遮；别的样子照遮。
    func testCodeNamesAreNotMistakenForOpaqueData() {
        XCTAssertEqual(ErrorDigest.text("certificate_key_mismatch"), "certificate_key_mismatch", "正好 24 个字符")
        XCTAssertEqual(
            ErrorDigest.redacting("problem=control_connection_refused_before_pair_verify"),
            "problem=control_connection_refused_before_pair_verify", "45 个字符的代号")
        XCTAssertEqual(
            ErrorDigest.text("retry_3_of_8_after_session_start"), "retry_3_of_8_after_session_start")
        let padded = "TWFueSBoYW5kcyBtYWtlIGxpZ2h0IHdvcms="
        XCTAssertEqual(
            ErrorDigest.text("sig=\(padded)"), "sig=…(\(padded.count - 1))=", "键和值不连成一串；末尾补的 = 留在外面")
        XCTAssertEqual(
            ErrorDigest.of(ContentSourceError.unavailable("transport.private_key_not_in_expected_format")),
            "ContentSourceError.unavailable(transport.private_key_not_in_expected_format)")
        XCTAssertEqual(ErrorDigest.text("ab12cd34_ef56ab78_cd90ef12"), "…(26)", "词里字母数字混着：不是代号")
        XCTAssertEqual(ErrorDigest.text("Zm9vYmFy_QmFzZTY0_dXJsU2FmZQ"), "…(28)", "大小写混着：不是代号")
        XCTAssertEqual(ErrorDigest.text("AbCdEfGh_IjKlMnOp_QrStUvWx"), "…(26)", "全是字母但大小写混着：也不是")
        XCTAssertEqual(ErrorDigest.text("02434C53-4401-4C4C-8000-02434C534401"), "…(36)", "UUID 照遮")
        XCTAssertEqual(
            ErrorDigest.text("abcdefghijklmnopq_abcdefghijklmnopq"), "…(35)", "一个词 17 个字母：不像词了")
    }

    func testValuesOfSecretLookingKeysAreRedacted() {
        XCTAssertEqual(ErrorDigest.text("配对失败 pin=3939"), "配对失败 pin=<redacted>")
        XCTAssertEqual(ErrorDigest.text("setupPIN: 3939 不对"), "setupPIN: <redacted> 不对")
        XCTAssertEqual(ErrorDigest.text("btPin = 123456"), "btPin = <redacted>")
        XCTAssertEqual(ErrorDigest.text("Password : hunter2 之后的话照留"), "Password : <redacted> 之后的话照留")
        XCTAssertEqual(
            ErrorDigest.text("sharedSecret=abc token:xyz"), "sharedSecret=<redacted> token:<redacted>")
        XCTAssertEqual(ErrorDigest.text("passcode=0000 psk: abcd"), "passcode=<redacted> psk: <redacted>")
        XCTAssertEqual(
            ErrorDigest.text("privateKey=a ltsk: b ltpk=c pwd=d passwd: e passphrase=f"),
            "privateKey=<redacted> ltsk: <redacted> ltpk=<redacted> pwd=<redacted> passwd: <redacted> "
                + "passphrase=<redacted>")
        XCTAssertEqual(ErrorDigest.text("没有 pin 这个字段"), "没有 pin 这个字段", "后面不是 = 或 : 就不是键值写法")
        XCTAssertEqual(ErrorDigest.text("步骤 step=3 超时"), "步骤 step=3 超时", "别的键照留")
    }

    /// 带引号的写法（JSON、属性表的文字形式）：键后面的引号跳过去，带引号的值遮到配对的引号。
    func testQuotedKeysAndQuotedValuesAreRedactedToo() {
        XCTAssertEqual(
            ErrorDigest.text(#"收到 {"pin": "3939", "name": "车"}"#), #"收到 {"pin": <redacted>, "name": "车"}"#)
        XCTAssertEqual(
            ErrorDigest.text(#"{"setupPIN":"39 39","n":1}"#), #"{"setupPIN":<redacted>,"n":1}"#, "值里有空格")
        XCTAssertEqual(
            ErrorDigest.text(#"{"password":"ab\"cd ef","n":1}"#), #"{"password":<redacted>,"n":1}"#,
            "值里有转义的引号：不在那里停")
        XCTAssertEqual(ErrorDigest.text("'btPin' = '12 34' 之后"), "'btPin' = <redacted> 之后")
        XCTAssertEqual(ErrorDigest.text(#"password="abc def"#), "password=<redacted>", "引号没有配对：遮到行尾")
        XCTAssertEqual(ErrorDigest.text(#"{"pin":3939,"n":1}"#), #"{"pin":<redacted>"#, "不带引号的值遮到下一个空白：宁可多遮")
    }

    /// 不带引号的值一直遮到空白。口令自己带逗号、分号、括号的遮全；后面紧跟着的像是下一个字段也不停——
    /// 分不出那是字段还是口令的后半截。
    func testAnUnquotedSecretValueWithPunctuationInItIsStillRedactedWhole() {
        XCTAssertEqual(
            ErrorDigest.redacting("fields=info.mac:0,info.pwd:8,info.ssid:3 stops=1"),
            "fields=info.mac:0,info.pwd:<redacted> stops=1", "逗号后面像是下一个字段：不停")
        XCTAssertEqual(ErrorDigest.text("pin=3939,attempts=2 之后"), "pin=<redacted> 之后")
        XCTAssertEqual(ErrorDigest.text("token:abc;retry=3 之后"), "token:<redacted> 之后")
        XCTAssertEqual(ErrorDigest.text("password=ab,cd 之后"), "password=<redacted> 之后", "逗号后面不是字段")
        XCTAssertEqual(ErrorDigest.text("password=ab;cd,ef 之后"), "password=<redacted> 之后")
        XCTAssertEqual(ErrorDigest.text("password=ab,12:34 之后"), "password=<redacted> 之后", "逗号后面是数，不是名字")
        XCTAssertEqual(ErrorDigest.text("password=ab, 之后"), "password=<redacted> 之后", "逗号后面什么都没有")
        XCTAssertEqual(ErrorDigest.text("password=ab,cd"), "password=<redacted>", "逗号后面到头了")
        XCTAssertEqual(ErrorDigest.text("password=ab) 之后"), "password=<redacted> 之后", "括号不停")
        XCTAssertEqual(ErrorDigest.text("psk=ab}cd]ef)gh 之后"), "psk=<redacted> 之后")
        XCTAssertEqual(ErrorDigest.text("password=,next=1 之后"), "password=<redacted> 之后", "值的头一个字符就是逗号")
        XCTAssertEqual(ErrorDigest.text("password=ab，cd：ef 之后"), "password=<redacted> 之后", "全角的标点不是分隔")
    }

    /// 网址里夹着的用户名和口令、请求头里的凭据。
    func testCredentialsInsideAddressesAndHeadersAreRedacted() {
        XCTAssertEqual(
            ErrorDigest.text("打不开 ftp://admin:s3cr3t@192.168.1.9/x 这个地址"),
            "打不开 ftp://<redacted>@192.168.1.9/x 这个地址")
        XCTAssertEqual(ErrorDigest.text("rtsp://user@host:554/a"), "rtsp://<redacted>@host:554/a", "只有用户名也遮")
        XCTAssertEqual(
            ErrorDigest.text("http://u:p@ss/w@host/path"), "http://<redacted>@host/path",
            "口令里带 @ 和 /：遮到最后一个 @")
        XCTAssertEqual(
            ErrorDigest.text("http://192.168.1.9:8080/api 连不上"), "http://192.168.1.9:8080/api 连不上", "没有 @ 的不动"
        )
        XCTAssertEqual(
            ErrorDigest.text("见 http://host/a 和 someone@example.org"),
            "见 http://host/a 和 someone@example.org",
            "空白之后的 @ 不算这个网址的")
        XCTAssertEqual(
            ErrorDigest.text("Authorization: Bearer abc.def-12 后面的也算值"), "Authorization: <redacted>")
        XCTAssertEqual(ErrorDigest.text("Proxy-Authorization: Basic YTpi"), "Proxy-Authorization: <redacted>")
        XCTAssertEqual(ErrorDigest.text("Cookie: sid=abc; theme=dark"), "Cookie: <redacted>")
        XCTAssertEqual(ErrorDigest.text("回了 Bearer abcdef 之后"), "回了 Bearer <redacted> 之后", "没有冒号，隔着空格就是凭据")
        XCTAssertEqual(ErrorDigest.text("bearer=xyz ok"), "bearer=<redacted> ok")
        XCTAssertEqual(ErrorDigest.text("没有 cookie 这个头"), "没有 cookie 这个头", "后面不是 = 或 : 就不是键值写法")
    }

    func testPEMBlocksControlCharactersAndExtraLinesAreDropped() {
        XCTAssertEqual(
            ErrorDigest.text("读到 -----BEGIN PRIVATE KEY----- MIIEvQ"), "读到 <redacted>", "PEM 起头之后整段不要")
        XCTAssertEqual(
            ErrorDigest.text("读到 -----BEGIN PRIVATE KEY----- MIIEvQ -----END PRIVATE KEY----- 之后"),
            "读到 <redacted> 之后", "有头有尾：只去掉这一段")
        XCTAssertEqual(
            ErrorDigest.text("握手被拒\n-----BEGIN PRIVATE KEY-----\nMIIE"), "握手被拒", "只留第一行：后面跟着什么都不带")
        XCTAssertEqual(ErrorDigest.text("坏\u{7}包\t在第 3\u{7F} 步"), "坏包在第 3 步", "控制字符去掉")
        let long = String(repeating: "很长的原因，", count: 60)
        let cut = ErrorDigest.text(long)
        XCTAssertEqual(cut.count, ErrorDigest.textLimit + 1)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertEqual(ErrorDigest.text(""), "")
    }

    // MARK: 不是错误的自由文字

    func testRedactingKeepsEveryLineOnOneLineAndDoesNotCut() {
        XCTAssertEqual(
            ErrorDigest.redacting("第一行 pin=1\n\n第二行 0123456789abcdef0123\r\n第三行"),
            "第一行 pin=<redacted> 第二行 …(20) 第三行", "每一行都去敏；行之间一个空格；空行不要")
        let long = String(repeating: "很长的说明，", count: 500)
        XCTAssertEqual(ErrorDigest.redacting(long), long, "不截短")
        XCTAssertEqual(ErrorDigest.redacting(""), "")
        XCTAssertEqual(ErrorDigest.redacting("\n\t\n"), "")
        XCTAssertEqual(ErrorDigest.redacting("甲\n\u{7}\n乙"), "甲 乙", "只有控制字符的行也算空行")
        XCTAssertEqual(ErrorDigest.redacting("客厅的车 HeadUnit-0001"), "客厅的车 HeadUnit-0001", "平常的短文字原样")
    }

    func testRedactingRemovesWholePEMBlocksAcrossLines() {
        let pem =
            "-----BEGIN CERTIFICATE-----\nMIIBkTCB+wIJAKHBfpegPjMCMA0G\nCSqGSIb3DQEBCwUA\n-----END CERTIFICATE-----"
        XCTAssertEqual(ErrorDigest.redacting("证书：\n\(pem)\n之后的话"), "证书： <redacted> 之后的话")
        XCTAssertEqual(
            ErrorDigest.redacting("甲 \(pem) 乙 \(pem) 丙"), "甲 <redacted> 乙 <redacted> 丙", "有几段去几段")
        XCTAssertEqual(
            ErrorDigest.redacting("前面\n-----BEGIN PRIVATE KEY-----\nMIIE\n更多"), "前面 <redacted>",
            "只有开头没有结尾：从开头到末尾都不要")
        XCTAssertEqual(
            ErrorDigest.redacting("前面 -----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY"),
            "前面 <redacted>",
            "结尾那一行没写完：也当没有结尾")
    }

    /// 源头过一道、落盘前再过一道：第二道不能把第一道的结果改掉。
    /// 「记一笔」的字段名字和值是分开存的：值单独去敏时看不到名字，所以要能只凭名字问「这一项的值能不能留」。
    func testFieldNamesThatHoldSecretsAreRecognised() {
        let secret = [
            "pin", "PIN", "password", "Password", "passwd", "pwd", "passcode", "passphrase", "psk", "secret",
            "token", "key", "ltsk", "ltpk", "ssid", "SSID", "setupPIN", "btPin", "sharedSecret", "privateKey",
            "wifi_password", "wifi.password.len", "accessToken2", "api-key",
            "authorization", "Authorization", "proxy-authorization", "cookie", "setCookie", "bearer",
        ]
        for name in secret { XCTAssertTrue(ErrorDigest.isSecretKey(name), name) }
        // 诊断里现在在用的字段名：一个都不能被当成秘密，不然读诊断的人看到的是一排「已遮」。
        let ordinary = [
            "", "n", "status", "reason", "stage", "detail", "cause", "code", "why", "kind", "interface",
            "port",
            "wifi", "secured", "channel", "count", "codec", "keyframe", "bytes", "width", "height", "fps",
            "by",
            "sink", "peer", "source", "last", "lastAt", "castMs", "state", "unclean", "during", "frames",
            "afterMs", "path", "ms", "asks", "granted", "event", "bind", "moved", "id", "retry", "linked",
            "auth", "identified", "accepted", "requested", "transports", "states", "shapes", "hotspot",
            "controllers", "pairedPhones", "peerAdmission", "aacLC44", "aacLC48", "opus16", "opus24",
            "opus48",
            "name", "main", "selector", "type", "call", "what", "error", "topic", "limit", "session",
            "willTerminate",
        ]
        for name in ordinary { XCTAssertFalse(ErrorDigest.isSecretKey(name), name) }
        XCTAssertEqual(ErrorDigest.redacted, "<redacted>")
        // Wi‑Fi 的名称在自由文字里也按口令办。
        XCTAssertEqual(ErrorDigest.redacting("joined ssid=HomeNet ok"), "joined ssid=<redacted> ok")
    }

    func testRedactingAlreadyRedactedTextChangesNothing() {
        let key = String(repeating: "0123456789abcdef", count: 4)
        let samples = [
            "配对失败 pin=3939，私钥 \(key) 不对",
            #"收到 {"pin": "3939", "name": "车"}"#,
            #"{"setupPIN":"39 39","n":1}"#,
            "证书：\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n之后的话",
            "Password : hunter2 之后\n第二行 token:xyz",
            "ProtocolError.timedOut(等待业务通道反连)",
            "NSPOSIXErrorDomain#61",
            "fields=info.pwd:8,info.ssid:3 stops=1",
            "pin=3939, attempts=2",
            "打不开 ftp://admin:s3cr3t@192.168.1.9/x 这个地址",
            "http://u:p@ss/w@host/path",
            "Authorization: Bearer abc.def-12 后面的",
            "Cookie: sid=abc; theme=dark",
            "回了 Bearer abcdef 之后",
            "event=parameterSetsChangedWithoutKeyframe",
        ]
        for sample in samples {
            let once = ErrorDigest.redacting(sample)
            XCTAssertEqual(ErrorDigest.redacting(once), once, "原文：\(sample)")
        }
    }
}
