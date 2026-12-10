import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver

/// 接收页的静态守卫。页面的真实行为由 `Tools/browser-e2e`（真 Chrome）验证；这里只守住两件
/// 不需要浏览器就能查、且一旦破坏整页就废的事：老语法约束、与线协议的对应。
final class BrowserReceiverPageTests: XCTestCase {
    private var script: String {
        let html = BrowserReceiverPage.html
        guard let open = html.range(of: "<script>"), let close = html.range(of: "</script>") else {
            return ""
        }
        return String(html[open.upperBound..<close.lowerBound])
    }

    /// MSE 回退面向的是老车机 WebView：脚本里出现一个它不认识的语法，整页就不执行。
    func testScriptUsesOnlyLegacySyntax() {
        let script = self.script
        XCTAssertFalse(script.isEmpty, "页面应内联一段脚本")
        let forbidden: [(String, String)] = [
            ("=>", "箭头函数（Chrome 45 之前没有）"),
            ("async ", "async 函数（Chrome 55 之前没有）"),
            ("await ", "await"),
            ("?.", "可选链（Chrome 80 之前没有）"),
            ("??", "空值合并"),
            ("`", "模板字符串"),
            ("let ", "let 声明"),
            ("const ", "const 声明"),
            ("class ", "class 声明"),
        ]
        for (token, why) in forbidden {
            XCTAssertFalse(script.contains(token), "接收页脚本不应使用\(why)：出现了 \(token.debugDescription)")
        }
    }

    /// 页面是 Swift 多行字符串：反斜杠会被 Swift 当转义吃掉，悄悄改掉脚本内容。
    func testPageHasNoBackslashes() {
        XCTAssertFalse(BrowserReceiverPage.html.contains("\\"))
    }

    /// 真 Chrome 端到端脚本（`Tools/browser-e2e/run.mjs`）照原话认卡片。拿这些句子做「该出现」的检查时，页面的字
    /// 改了脚本没跟会红；做「不该出现」的检查时，没跟就永远过，没人看得出（改用词时
    /// 真漏了一处：页面已经是「未能开始」，脚本里「不该说没能开始」那一句还认着旧字）。所以守着：脚本里认卡片的
    /// 每一句、每一个词，页面里都得原样有。
    func testEveryCardPhraseTheEndToEndScriptLooksForIsOnThePage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let e2e = try String(
            contentsOf: root.appendingPathComponent("Tools/browser-e2e/run.mjs"), encoding: .utf8)
        let page = BrowserReceiverPage.html

        func captures(_ pattern: String, in text: String) throws -> [[String]] {
            let regex = try NSRegularExpression(pattern: pattern)
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
                (1..<match.numberOfRanges).map { index in
                    Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
                }
            }
        }

        // 三组常数：const ADJUSTING = ['…', '…'], STOPPED = ['…', '…']; const LOST = ['…', '…'];
        var named: [String: [String]] = [:]
        for found in try captures(#"\b(ADJUSTING|STOPPED|LOST) = \[([^\]]*)\]"#, in: e2e) {
            named[found[0]] = try captures(#"'([^']*)'"#, in: found[1]).map { $0[0] }
        }
        XCTAssertEqual(
            Set(named.keys), ["ADJUSTING", "STOPPED", "LOST"], "脚本里认卡片的三组常数换了样子，这条守卫要跟着改")
        for (name, phrases) in named {
            XCTAssertEqual(phrases.count, 2, "\(name) 该是中英文各一句：\(phrases)")
            for phrase in phrases {
                XCTAssertTrue(page.contains(phrase), "脚本的 \(name) 认「\(phrase)」，页面里没有这一句了")
            }
        }

        // 拿正则认卡片的几处：/甲|乙/.test(xxx.card)、/甲|乙/i.test(xxx.card)
        let tested = try captures(#"/([^/\n]+)/(i?)\.test\(\w+\.card\)"#, in: e2e)
        XCTAssertGreaterThanOrEqual(tested.count, 3, "脚本里拿正则认卡片的地方换了样子，这条守卫要跟着改")
        let lowered = page.lowercased()
        for found in tested {
            for word in found[0].split(separator: "|").map(String.init) {
                let there = found[1] == "i" ? lowered.contains(word.lowercased()) : page.contains(word)
                XCTAssertTrue(there, "脚本拿「\(word)」认卡片，页面里没有这几个字了")
            }
        }

        // 认状态行的几处：status.includes('重连')、offlineStatus.includes('重连')、status.includes('开启声音')。
        // 状态行平时不显示，可是脚本照原话认、观众报告里也带着。改用词时动过它一回：这里几秒钟就能说出来的事，
        // 是真 Chrome 那边跑了好几分钟、红了 5 条才知道的。
        let statusWords = Set(try captures(#"\w*[sS]tatus\.includes\('([^']+)'\)"#, in: e2e).map { $0[0] })
        XCTAssertGreaterThanOrEqual(statusWords.count, 2, "脚本里认状态行的地方换了样子，这条守卫要跟着改")
        for word in statusWords {
            XCTAssertTrue(page.contains(word), "脚本拿「\(word)」认状态行，页面里没有这几个字了")
        }
    }

    /// 换下来的解码器（重连、换尺寸之后）已经在解的那一帧可能晚一步才出来：不画，也不算这条连接「出画面了」。
    /// 出错那一头本来就先看「是不是现在这一只」，出画面这一头也先看。
    func testAFrameFromAReplacedDecoderIsNotDrawn() throws {
        let script = self.script
        let output = try XCTUnwrap(script.range(of: "output:function(f){"))
        let guarded = try XCTUnwrap(script.range(of: "if(dec!==mine) return;"))
        let drawn = try XCTUnwrap(
            script.range(of: "ctx.drawImage(f,0,0,cv.width,cv.height); stats.framesShown++; gotLive();"))
        XCTAssertTrue(
            output.upperBound <= guarded.lowerBound && guarded.upperBound <= drawn.lowerBound, "先看再画")
        XCTAssertTrue(script.contains("} finally { f.close(); }"), "不画的那一帧照样要关掉")
    }

    /// 几路声音各排各的时间线：声音包里「是哪一路」的那个字节（第 15 个）交给排播，排播按它取、存各自的钟。
    /// 都排在一条线上的话，同时来的两路会串着放、超出半秒的被丢掉。
    func testEachSoundLaneIsScheduledOnItsOwnTimeline() {
        let script = self.script
        XCTAssertTrue(script.contains("playPCM(dv.getUint32(9), u[13], u.subarray(15), u[14])"), "把是哪一路交给排播")
        XCTAssertTrue(script.contains("function playPCM(rate,ch,pcm,lane)"))
        XCTAssertTrue(script.contains("clock=audioClocks[lane]||0"), "取这一路自己的钟")
        XCTAssertTrue(script.contains("src.start(clock); audioClocks[lane]=clock+buf.duration"), "排完推这一路自己的钟")
        XCTAssertFalse(script.contains("audioClock+="), "不再有所有声音共用的那一个钟")
    }

    /// 真手机的媒体声音是一批一批来的（约 0.4 秒一批、一批十几包一起到）。每一路各留各的余量：放空过一次
    /// 就给这一路加一档，加到 320 毫秒为止；成批来的那一路「排得太远就丢」的线放宽——不然下一批晚到一点就
    /// 断一下，每批的尾巴还会被丢。行为由真 Chrome 的用例 `audio-batched` 验，这里只守着那几句还在。
    func testALaneThatRanDryGetsMoreRoomAndBatchedLanesGetMoreHeadroom() {
        let script = self.script
        XCTAssertTrue(
            script.contains("var base=lane===2?0.2:0.04, room=audioRoom[lane]||(audioRoom[lane]=base);"),
            "每一路取自己的余量：开头 40 毫秒，高质量的那一路（真手机的媒体声音）开头 200 毫秒")
        let grow = "audioGaps++; room=Math.min(0.32,room+0.08); audioRoom[lane]=room; audioCalm[lane]=now;"
        XCTAssertTrue(script.contains(grow), "连着放的中间放空的这一路加一档余量，不超过 320 毫秒")
        XCTAssertTrue(script.contains("clock=now+room;"), "放空之后从「现在 + 余量」起排")
        XCTAssertTrue(
            script.contains("if(at-(audioBurst[lane]||-1e9)>60){ audioBurst[lane]=at; audioRun[lane]=0; }")
                && script.contains("if(audioRun[lane]>0.2) audioBatched[lane]=at;"),
            "60 毫秒之内到了 0.2 秒以上的算成批来的（按 performance.now() 的到达时刻，不按声音时钟）")
        let cap =
            "if(clock-now>room+(at-(audioBatched[lane]||-1e9)<5000?0.75:0.5)){ audioSkipped++; return; }"
        XCTAssertTrue(script.contains(cap), "成批来的那一路排得远是常态，丢包的线放宽；5 秒没再成批就不算了")
        XCTAssertTrue(
            script.contains("audioGaps:audioGaps, audioRoom:audioRoom")
                && script.contains("audioBatched:batchedLanes()"),
            "放空过几次、各路的余量、哪几路成批，都报得出来")
        XCTAssertFalse(script.contains("if(clock-now>0.5)"), "不再是所有的路都按半秒丢")
        XCTAssertFalse(script.contains("audioLast"), "不再拿声音时钟比两包是不是前后脚到的（一格几毫秒到几十毫秒）")
    }

    /// 余量不是只升不降，断线重连也不算放空：
    /// - 换了一条连接：排出去的声音留着放完，各路的下一包算重新起排——早先它被算成「刚放空」，一次短的断线
    ///   就给这一路永久加 80 毫秒。
    /// - 重新起排的那一下（头一回来、换了连接、停了两秒以上又来），要是离上次动余量过了 15 秒、刚放完的那一段
    ///   离放空最近的一次也还剩 0.1 秒以上，降一档；连着放的中间不降（要降就得砍声音）。
    /// 行为由真 Chrome 的用例 `audio-reconnect` 验，这里只守着那几句还在。
    func testAReconnectIsNotAGapAndRoomComesBackDownOnAFreshStart() {
        let script = self.script
        let restarts =
            "function audioRestarts(){ var k; for(k in audioClocks) audioFresh[k]=1; audioRun={}; audioBurst={}; }"
        XCTAssertTrue(script.contains(restarts), "换连接：时间线不清（新来的不和排出去的叠），各路记成重新起排")
        XCTAssertTrue(
            script.contains("closeDecoder(); resetMSE(); audioRestarts(); fmt=null; notice='';"),
            "每条新连接连上的时候叫它")
        XCTAssertTrue(
            script.contains("var fresh=!clock||audioFresh[lane]||now-clock>=2; audioFresh[lane]=0;"),
            "重新起排的三种情形")
        XCTAssertTrue(script.contains("if(!fresh){"), "重新起排的那一下放空不算断")
        XCTAssertTrue(
            script.contains("} else if(fresh&&clock<now+room){"),
            "换了连接连得快、前一条排下的还没放完但不够一档：补足到一档（真 Chrome 用例 audio-quick-reconnect 验）")
        let shrink =
            "} else if(room>base&&now-(audioCalm[lane]||0)>=15&&(audioSlack[lane]===undefined||audioSlack[lane]>=0.1)){"
        XCTAssertTrue(script.contains(shrink), "降一档的条件")
        XCTAssertTrue(
            script.contains("room=Math.max(base,room-0.08); audioRoom[lane]=room; audioCalm[lane]=now;"),
            "一次降一档，不低于这一路起头的数")
        let slack =
            "} else if(audioSlack[lane]===undefined||clock-now<audioSlack[lane]) audioSlack[lane]=clock-now;"
        XCTAssertTrue(script.contains(slack), "没放空的时候记下离放空最近的一次")
    }

    /// 「原始大小」是默认的：一个画面像素正好一个屏幕像素，窗口比画面大也不拉大——缩放过的画面是
    /// 糊的，所以默认不做。按屏幕像素算（设备像素比 2 的屏上画面占的 CSS 像素是一半）；缩和挪
    /// 都用变换做（设备像素比带小数时 CSS 的宽高和位置不是整数，排版会凑到 1/64，差出一个像素的边）；窗口的
    /// 屏幕像素放不下才等比缩小。地址里给了 `?size=fit` 才铺满。行为由真 Chrome 的用例 `*-native-size` 从截图
    /// 上量，这里只守着那几句还在。
    func testNativeSizePutsOnePicturePixelOnOneScreenPixel() {
        let script = self.script
        XCTAssertTrue(
            script.contains("var sizeMode=/[?&]size=fit(&|$)/.test(location.search)?'fit':'native';"),
            "默认原始大小（不拉大），地址里给了 size=fit 才铺满")
        XCTAssertTrue(
            script.contains(
                "var dpr=window.devicePixelRatio||1, vw=Math.round(window.innerWidth*dpr), "
                    + "vh=Math.round(window.innerHeight*dpr);"),
            "窗口按屏幕像素算")
        XCTAssertTrue(
            script.contains("var natural=sizeMode==='native'&&w&&h&&w<=vw&&h<=vh, st=el.style;"),
            "屏幕像素放得下才按原始大小摆")
        let move =
            "var move=natural?'translate('+(Math.floor((vw-w)/2)/dpr)+'px,'+(Math.floor((vh-h)/2)/dpr)+'px) "
            + "scale('+(1/dpr)+')':'';"
        XCTAssertTrue(script.contains(move), "左上角落在整的屏幕像素上，整个缩到「÷ 设备像素比」")
        XCTAssertTrue(
            script.contains("st.width=natural?w+'px':''; st.height=natural?h+'px':'';"),
            "元素按画面的像素数定大小；铺满时交还给样式表")
        XCTAssertTrue(
            script.contains("window.addEventListener('resize',viewChanged);")
                && script.contains("setInterval(place,1000);")
                && script.contains("mv.addEventListener('resize',place);"),
            "窗口变了、设备像素比变了、画面尺寸变了都重新摆")
        XCTAssertTrue(script.contains("size:sizeMode, placed:placed"), "统计里报得出要的是哪种、实际摆成了哪种")
    }

    /// 页面身上带着自己这一版的记号，手机在问候里报的是同一个。对不上——手机上的 App 更新过、车机上开着的
    /// 这一页还是旧的——页面自己重新载入一次，同一版只试一次。行为由真 Chrome 的用例
    /// `page-reloads-after-app-update` 验，这里守着记号填进去了、那几句还在。
    func testThePageCarriesItsVersionAndReloadsOnceWhenThePhoneAnnouncesAnother() {
        let version = BrowserReceiverPage.version
        XCTAssertEqual(version.count, 8)
        XCTAssertTrue(version.allSatisfy(\.isHexDigit), version)
        XCTAssertTrue(BrowserReceiverPage.html.contains("var PAGE='\(version)';"), "页面身上带着这一版的记号")
        XCTAssertFalse(BrowserReceiverPage.html.contains("@PAGE@"), "占位的那个词不该发出去")
        XCTAssertNotEqual(BrowserReceiverPage.template, BrowserReceiverPage.html)
        let script = self.script
        XCTAssertTrue(script.contains("if(m.page&&m.page!==PAGE&&staleFor(m.page)){"), "对不上、还没为它试过才重新载入")
        XCTAssertTrue(script.contains("location.reload(); return; }"))
        XCTAssertTrue(
            script.contains("if(sessionStorage.getItem('castlink.reloadedFor')===version) return false;"),
            "同一版只试一次")
        XCTAssertTrue(script.contains("}catch(e){ return false; }"), "记不下来就不试，免得没完没了地转")
    }

    /// 对面没了、这头的连接看着还连着（手机掉过一次网、手机上的 App 重开过）：页面每秒问候一句，连着三句
    /// 没有任何回音就撇开这条连接另起一条；正在连的 5 秒没连上也撇开重来。行为由真 Chrome 的用例
    /// `mse-stale-connection` / `webcodecs-stale-connection` 验，这里只守着那几句还在。
    func testPageGivesUpOnAConnectionThatStoppedAnswering() {
        let script = self.script
        XCTAssertTrue(script.contains("if(unanswered>=3){ abandon(); return; }"), "连问三句没回音就撇开")
        XCTAssertTrue(script.contains("unanswered++;"), "每问一句记一笔")
        XCTAssertTrue(
            script.contains("ws.readyState===0&&Date.now()-connectStarted>5000"), "5 秒连不上就撇开重来")
        XCTAssertTrue(script.contains("function abandon(){"), "撇开：不等它自己走完关闭")
    }

    /// 好好连着的连接掉了（手机的 Wi‑Fi 闪了一下、手机上停了又开），对面多半马上就回来：头三次试得紧
    /// （0.3 / 0.5 / 0.7 秒），都连不上才回到每 1.5 秒一次，一连上这个数就清掉。「好好连着」是对面有过回音、
    /// 而且从那时起过了 5 秒以上——刚连上就被掐的观众不该因此连得更勤。被对面关掉的、页面自己撇开的都算。行为由真
    /// Chrome 的用例 `quick-reconnect` 从连接连进来的时刻量，这里只守着那几句还在。
    func testAConnectionThatLastedIsRetriedQuicklyAtFirst() {
        let script = self.script
        XCTAssertTrue(
            script.contains("function lasted(s){ return !!s.heardAt&&Date.now()-s.heardAt>=5000; }"),
            "好好连着过：有过回音、从头一次有回音算起 5 秒以上")
        XCTAssertTrue(
            script.contains("if(!sock.heardAt){ sock.heardAt=Date.now(); quickRetries=0; }"),
            "头一次有回音：时刻记在这条连接上，那个数清掉")
        XCTAssertTrue(script.contains("if(lasted(sock)) quickRetries=3;"), "被对面关掉的")
        XCTAssertTrue(script.contains("if(lasted(s)) quickRetries=3;"), "页面自己撇开的")
        XCTAssertTrue(
            script.contains("if(quickRetries>0){ base=[700,500,300][quickRetries-1]; quickRetries--; }"),
            "头三次 0.3 / 0.5 / 0.7 秒，用一次少一次")
        XCTAssertTrue(script.contains("var base=1500;"), "平时每 1.5 秒一次")
    }

    /// 向手机自报的数从这条连接算起：连上的那一刻记下各个累计数，自报时减掉（
    /// 真机记录里页面重连、换了一趟投屏之后，一幅画面都没给它，它却报「收到三千多帧」，「连上了一帧都没收到」
    /// 就看不出来了）。出错的次数只算还没向手机报过的：出错的那一下连接当场就不要了，要到下一条连接上才报得
    /// 出去。真浏览器里的行为见 `Tools/browser-e2e` 的 `*-report-per-connection`。
    func testReportedNumbersStartFromThisConnection() {
        let script = BrowserReceiverPage.html
        XCTAssertTrue(
            script.contains(
                "var reportBase={framesIn:0, shown:0, audio:0, errors:0, fit:0}, errorsTotal=0, errorsTold=0;"
            ))
        XCTAssertTrue(
            script.contains(
                "reportBase={framesIn:stats.framesIn, shown:shown(), audio:audioPlayed, errors:errorsTold, "
                    + "fit:fitFrames};"),
            "连上的那一刻记下")
        XCTAssertTrue(
            script.contains("n=errorsTotal-reportBase.errors, got=stats.framesIn-reportBase.framesIn;"))
        XCTAssertTrue(
            script.contains("framesIn:got, framesShown:Math.max(0,Math.min(shown()-reportBase.shown,got)),"),
            "自报的是这条连接上的数；显示的不比收到的多")
        XCTAssertTrue(script.contains("audioPlayed:audioPlayed-reportBase.audio,"))
        XCTAssertTrue(
            script.contains("errors:n, lastError:n?String(stats.errors[stats.errors.length-1]):'',"))
        XCTAssertTrue(script.contains("errorsTold=errorsTotal;"), "报出去了的下一条连接不再带着")
        XCTAssertTrue(script.contains("function fail(t){ errorsTotal++; stats.errors.push(t);"))
        // 页面自己看的累计数（调试口、状态栏的帧率）不跟着改。
        XCTAssertTrue(
            script.contains(
                "framesIn:stats.framesIn, framesShown:shown(), fit:Math.round(fitFrames), appended:stats.appended"
            ))
    }

    /// 自报里多一个数：按帧到的间隔，屏上最多画得下几帧（一帧离上一帧不到一个刷新周期的，按隔了几成算；按每秒
    /// 刷新 60 次）。拿它和上屏的帧数比，手机那头的记录才分得出「本来就画不下」和「浏览器收到了没画」——处理器紧的
    /// 时候 MSE 这条路只画得出八成（真 Chrome 里量的），车机浏览器走的正是这条路。两条解码路径上每收到一帧
    /// 都算；和别的数一样从这条连接算起，不比收到的多。算得对不对由真 Chrome 的用例量（`*-60fps-burst`：涌进来
    /// 的 24 帧只算得下一两帧；`demo-720p30-mse`：匀着来的差不多帧帧算得下），这里只守着那几句还在。
    func testThePageReportsHowManyFramesCouldHaveBeenShown() {
        let script = BrowserReceiverPage.html
        XCTAssertTrue(script.contains("var fitFrames=0, lastArrival=0;"))
        XCTAssertTrue(
            script.contains("fitFrames+=lastArrival?Math.min(1,(now-lastArrival)*0.06):1;"),
            "隔够一个刷新周期（1000 / 60 毫秒）算一整帧，不够的按几成算；头一帧算一整帧")
        XCTAssertEqual(
            script.components(separatedBy: "stats.framesIn++; arrived();").count - 1, 2,
            "两条解码路径上收到一帧画面的地方各一处")
        XCTAssertTrue(
            script.contains("framesFit:Math.max(0,Math.min(Math.round(fitFrames-reportBase.fit),got)),"),
            "自报的是这条连接上的数，不比收到的多")
        XCTAssertEqual(
            script.components(separatedBy: "lastArrival=0;").count - 1, 2,
            "新的连接上头一帧不和上一条连接的最后一帧比：连上的那一刻清掉（另一处是变量自己的初值）")
    }

    /// 没有 requestVideoFrameCallback 的老浏览器（车机上多的是）读「放出了多少帧」用的那两个数，视频元素每次重连
    /// 都重置、从头数。不垫上之前那一段的话，减掉连上时记下的数就是负的——重连之后一直报「一帧都没放出来」。
    func testTheOldBrowsersFrameCountNeverGoesBackwards() {
        let script = BrowserReceiverPage.html
        XCTAssertTrue(script.contains("var polledBase=0, polledLast=0;"))
        XCTAssertTrue(script.contains("if(n<polledLast) polledBase+=polledLast;"))
        XCTAssertTrue(script.contains("return polledBase+polledLast;"))
    }

    /// 手机在这条连接上说过 end（收场、或者要换尺寸重来）之后才上屏的帧不算「这条连接出了画面」：那是解码器里
    /// 还排着的旧帧。算的话，刚说的「正在按此屏幕调整画面」会被冲掉、连接一关变成「连接断开」——刚连上就拿到一
    /// 整段留着的画面、手机紧跟着说要换尺寸的那位最容易撞上（真 Chrome 的 `follow-screen` 红过）。
    func testFramesShownAfterThePhoneSaidEndDoNotCountAsLive() {
        let script = BrowserReceiverPage.html
        XCTAssertTrue(script.contains("var saidEnd=false;"))
        XCTAssertTrue(script.contains("saidEnd=true;"), "说过 end 就记下")
        XCTAssertTrue(
            script.contains("if(saidEnd||!(ws&&ws.readyState===1)){ render(); return; }"),
            "说过 end、或者连接不在了：这一帧不算出了画面")
        XCTAssertTrue(script.contains("liveVideo=false; lostAt=0; saidEnd=false; render();"), "新连接连上时清掉")
    }

    /// 解码接连出错的页面（这块屏解不了这路画面）不能一秒重连两三回：它每重连一回，手机那头都要重新给它一遍画面、
    /// 多半还要向手机要一个关键帧，别的观众跟着一直糊。一连上就出错的一次比一次等得久（0.3、1、3 秒，之后每 8 秒
    /// 一次），好好放了 5 秒以上才出的错还是马上重连。行为由真 Chrome 的用例 `decode-error-backoff` 量，这里只守着
    /// 那几句还在。
    func testDecodeErrorsRightAfterConnectingBackOff() {
        let script = self.script
        XCTAssertTrue(script.contains("var strikes=0, recoverWait=0;"))
        XCTAssertTrue(
            script.contains("if(s&&lasted(s)) strikes=0; else if(strikes<4) strikes++;"),
            "好好放过一阵的清零，一连上就出错的往上数，数到 4 为止")
        XCTAssertTrue(
            script.contains("recoverWait=[300,300,1000,3000,8000][strikes];"), "0.3、0.3、1、3 秒，之后 8 秒")
        XCTAssertTrue(
            script.contains("if(fastRetry){ base=recoverWait||300; recoverWait=0; }"),
            "重连前等的就是这个数；别的要快连的（撇开死连接、换尺寸）还是 0.3 秒")
    }

    /// 没有触摸屏的电脑上，页面拿滚轮和触控板合成手指：带 Ctrl 的滚轮（触控板两指捏合，浏览器报成这样）是两根
    /// 手指以光标为中心张开 / 并拢，不带的是一根手指反着拖；Safari 的捏合报的是 `gesture` 那一组。
    /// 合成的手指编号是 -1、-2（真指针的编号不是负数）；真手指按着不合成、按下时把合成的收掉；停 160 毫秒抬起。
    ///
    /// 规矩是「按下之后一定先动过一段才抬起」（按下就抬在手机上是一次点击，点中光标底下的按钮；
    /// 头一版在画面边上就是这样）：量先攒着，攒够了才按下、按下的同时走完；按下的地方往里让出余地；
    /// 到头先停在头上。行为由真 Chrome 的用例量（`Tools/browser-e2e/run.mjs` 的 `exerciseWheel`，逐处改坏都红），
    /// 这里只守着那几句还在。
    func testWheelAndTrackpadGesturesAreTurnedIntoFingers() {
        let script = self.script
        let pieces: [(String, String)] = [
            ("stage.addEventListener('wheel',function(e){", "接着滚轮"),
            ("},{passive:false});", "要拦得住浏览器自己的滚动和缩放，得说明不是只听不拦"),
            (
                "if(e.ctrlKey) pinchBy(Math.exp(-within(e.deltaY*unit,40)*0.008),e.clientX,e.clientY);",
                "带 Ctrl 的滚轮是缩放：往上滚（负数）张开，一格的量夹到 40"
            ),
            (
                "else dragBy(within(e.deltaX*unit,120),within(e.deltaY*unit,120),e.clientX,e.clientY);",
                "不带的是拖，一格的量夹到 120 像素"
            ),
            ("if(!c||!(factor>0)||factor===1) return;", "缩放的量是零：什么都不做（缩放当中也不抬起）"),
            ("if(wheel.af<1.3&&wheel.af*1.3>1) return;", "缩放攒够三成才按下"),
            ("var least=Math.min(c.w,c.h)*0.05;", "拖攒够画面短边的 5% 才按下"),
            ("if(Math.abs(wheel.ax)<least&&Math.abs(wheel.ay)<least) return;", "拖攒够了才按下"),
            ("wheel.cx=Math.min(Math.max(x,r.l+most),r.r-most);", "缩放的中心离左右两边至少留三成宽"),
            ("var sx=Math.min(Math.max(x,r.l+Math.max(ax,0)),r.r+Math.min(ax,0));", "拖的起点往里让，让到这一段走得完"),
            ("var sy=Math.min(Math.max(y,r.t+Math.max(ay,0)),r.b+Math.min(ay,0));", "拖的起点往里让（上下）"),
            ("to=Math.min(Math.max(wheel.half*factor,least),most);", "张到头、并到头先停在头上"),
            ("wheel.x=sx-ax; wheel.y=sy-ay;", "照滚的方向反着拖"),
            ("if(id!==-1&&id!==-2) wheelEnd();", "真手指按下，合成的当场收掉"),
            ("wheel.timer=setTimeout(wheelEnd,160);", "停 160 毫秒抬起"),
            ("down(-1,wheel.cx-from,wheel.cy); down(-2,wheel.cx+from,wheel.cy);", "合成的两根手指编号 -1、-2"),
            (
                "stage.addEventListener('gesturestart',function(e){ e.preventDefault(); wheel.scale=1; });",
                "捏合起手：倍数从头算"
            ),
            ("stage.addEventListener('gesturechange',function(e){", "捏合当中"),
            ("pinchBy(s/wheel.scale,e.clientX,e.clientY); wheel.scale=s;", "倍数是相对起手的，逐次相除"),
            ("stage.addEventListener('gestureend',function(e){ e.preventDefault(); });", "捏合收尾"),
        ]
        for (piece, why) in pieces {
            XCTAssertTrue(script.contains(piece), "\(why)：页面里少了「\(piece)」")
        }
        let yields = script.components(separatedBy: "if(realFingerDown()) return;").count - 1
        XCTAssertEqual(yields, 2, "滚轮、捏合两处都让着真手指")
        // 合成的手指每一次按下，后面紧跟着就是移动：没有「按下了先不动」的写法。（去掉空白再比，不认缩进。）
        let presses = script.components(separatedBy: "down(-1,").count - 1
        XCTAssertEqual(presses, 2, "合成的手指只在两处按下（缩放起手、拖起手）")
        let packed = script.filter { !$0.isWhitespace }
        XCTAssertTrue(
            packed.contains("down(-1,sx,sy);wheel.kind='drag';move(-1,wheel.x,wheel.y);"), "拖：按下紧跟着移动")
        let pinchPress =
            "down(-2,wheel.cx+from,wheel.cy);wheel.kind='pinch';move(-1,wheel.cx-to,wheel.cy);move(-2,wheel.cx+to,wheel.cy);"
        XCTAssertTrue(packed.contains(pinchPress), "缩放：按下紧跟着移动")
    }

    func testPageSpeaksTheWireProtocol() {
        let script = self.script
        // 连接端点与握手消息。
        XCTAssertTrue(script.contains("'/stream'"), "WebSocket 端点")
        XCTAssertTrue(
            script.contains("type:'ready'") && script.contains("decoder:decoderKind"), "ready 带上解码路径")
        XCTAssertTrue(script.contains("type:'touches'") && script.contains("type:'ping'"))
        // 二进制操作码要与 BrowserWire 一致。
        XCTAssertEqual([BrowserWire.opVideoKey, BrowserWire.opVideoDelta, BrowserWire.opAudio], [1, 2, 3])
        XCTAssertEqual([BrowserWire.opFmp4Init, BrowserWire.opFmp4Key, BrowserWire.opFmp4Delta], [4, 5, 6])
        for clause in ["op===1||op===2", "op===3", "op===4", "op===5||op===6"] {
            XCTAssertTrue(script.contains(clause), "页面应处理操作码分支 \(clause)")
        }
        // 自报带上窗口大小与设备像素比；窗口变了不等下一个周期就报。
        for field in [
            "type:'report'", "viewW:window.innerWidth", "viewH:window.innerHeight",
            "dpr:window.devicePixelRatio",
        ] {
            XCTAssertTrue(script.contains(field), "自报应带 \(field)")
        }
        XCTAssertTrue(script.contains("addEventListener('resize'"), "窗口变了要马上再报")
        // 两条解码路径都在，且可以强制指定。
        XCTAssertTrue(script.contains("VideoDecoder") && script.contains("MediaSource"))
        XCTAssertTrue(script.contains("decoder=(mse|webcodecs)"))
    }

    /// 投屏收场时手机发的最后一条消息：页面认得、两种代号各有一句话（中英都有），而且代号和线协议里的一字不差。
    /// 没有这一条的话，手机那边这一次没能开始、或者停了，页面只会回到「正在连接手机」干等。
    func testPageSaysHowTheCastEnded() throws {
        let script = self.script
        XCTAssertTrue(script.contains("m.type==='end'"), "页面要处理收场的那条消息")
        // 「出没出过画面」手机是按一条会话算的；中途重连过、新的会话还没出画面就收场，手机说的是「没出过」——
        // 可这一页前面放过。看过画面的人不该被告诉「本次投屏未能开始」：页面自己记着
        // 上一次收场之后放没放过画面，放过就照「已停止」说。行为由真 Chrome 的用例 `end-of-cast` 看卡片。
        XCTAssertTrue(script.contains("function gotLive(){"))
        XCTAssertTrue(script.contains("castVideo=true;"), "出画面的那一下记上")
        XCTAssertTrue(
            script.contains("endCode=(m.code==='not-started'&&!castVideo)?'not-started':'stopped';"),
            "这一页放过画面的话，收到「没出过」也照「已停止」说")
        XCTAssertTrue(
            script.contains("castVideo=false; liveVideo=false; status('投屏收场：'+endCode); render();"),
            "收场之后从头记：下一次投屏一帧没出就收场，才是「没能开始」")
        XCTAssertEqual(BrowserWire.EndCode.notStarted.rawValue, "not-started")
        XCTAssertEqual(BrowserWire.EndCode.stopped.rawValue, "stopped")
        XCTAssertTrue(script.contains("'not-started'"), "页面里认的代号要和线协议一致")
        for key in ["notStarted:'", "notStartedSub:'", "stopped:'", "stoppedSub:'"] {
            XCTAssertEqual(script.components(separatedBy: key).count - 1, 2, "\(key) 中英各一句")
        }
        // 两种语言说的是同一件事：去手机上看「为什么没能开始」（英文写成过「看停在哪」）。
        XCTAssertTrue(script.contains("notStartedSub:'请在手机的 CastLink 中查看未能开始的原因，"))
        XCTAssertTrue(
            script.contains("notStartedSub:'In CastLink on your phone, see why it didn’t start, then tap "))
        XCTAssertFalse(script.contains("see where it stopped"))
        XCTAssertTrue(script.contains("endCode=''"), "重新连上（hello）之后不再照上一次的收场说")
        // 收场的说法排在「已连上 / 正在连接」那几种前面：收到了就照它说，连接断了也一样。
        let end = try XCTUnwrap(script.range(of: "else if(endCode) showCard("))
        let live = try XCTUnwrap(script.range(of: "else if(open&&liveVideo)"))
        XCTAssertLessThan(end.lowerBound, live.lowerBound)

        let message = try XCTUnwrap(
            JSONSerialization.jsonObject(with: BrowserWire.encodeEnd(code: .notStarted)) as? [String: String])
        XCTAssertEqual(message, ["type": "end", "code": "not-started"])
        let stopped = try XCTUnwrap(
            JSONSerialization.jsonObject(with: BrowserWire.encodeEnd(code: .stopped)) as? [String: String])
        XCTAssertEqual(stopped, ["type": "end", "code": "stopped"])
    }

    /// 跟屏出流（按该听的那位观众窗口屏幕像素出流）的页面侧行为：地址带 `follow=0` 时在首条消息中声明不跟随；
    /// 收到「画面要换尺寸、马上重来」的告别不说停止，说「正在按此屏幕调整画面」，说到新画面出来为止，
    /// 10 秒没连回来才改说「已停止」。真浏览器里走一遍的在 `Tools/browser-e2e` 的 follow-screen。
    func testPageFollowsTheScreenAndSaysItIsAdjustingInsteadOfStopped() throws {
        let script = self.script
        XCTAssertTrue(script.contains("var follows=!/[?&]follow=0(&|$)/.test(location.search);"))
        XCTAssertTrue(script.contains("audioClock:true,follow:follows,"), "第一条消息里带着跟不跟")

        XCTAssertEqual(BrowserWire.EndCode.resizing.rawValue, "resizing")
        XCTAssertTrue(script.contains("if(m.code==='resizing'){"), "页面里认的代号要和线协议一致")
        let message = try XCTUnwrap(
            JSONSerialization.jsonObject(with: BrowserWire.encodeEnd(code: .resizing)) as? [String: String])
        XCTAssertEqual(message, ["type": "end", "code": "resizing"])
        for key in ["resizing:'", "resizingSub:'"] {
            XCTAssertEqual(script.components(separatedBy: key).count - 1, 2, "\(key) 中英各一句")
        }
        XCTAssertTrue(script.contains("resizing:'正在按此屏幕调整画面'"))

        // 这一次投屏还在：不动 castVideo、不记收场的代号；重连试得紧。
        XCTAssertTrue(
            script.contains("resizeOver(); resizing=true; liveVideo=false; quickRetries=3; fastRetry=true;"))
        // 说到新画面出来为止（连上了、画面还没到的时候也是这一句），排在真收场的说法后面。
        let end = try XCTUnwrap(script.range(of: "else if(endCode) showCard("))
        let live = try XCTUnwrap(script.range(of: "else if(open&&liveVideo)"))
        let adjusting = try XCTUnwrap(
            script.range(of: "else if(resizing) showCard(T.resizing,T.resizingSub,'',haveVideo);"))
        let connected = try XCTUnwrap(script.range(of: "else if(open) showCard("))
        XCTAssertLessThan(end.lowerBound, adjusting.lowerBound)
        XCTAssertLessThan(live.lowerBound, adjusting.lowerBound)
        XCTAssertLessThan(adjusting.lowerBound, connected.lowerBound)
        XCTAssertTrue(
            script.contains("liveVideo=true; lostAt=0; if(resizing) resizeOver(); render();"),
            "新画面出来了：不再说「正在调整」")
        // 10 秒：连都没连回来才照「已停止」说；真的收场来了，「正在调整」到此为止。
        XCTAssertTrue(script.contains("if(!(ws&&ws.readyState===1)){ endCode='stopped'; castVideo=false; }"))
        XCTAssertTrue(script.contains("},10000);"))
        // 真的收场来了：不再说「正在调整」。
        let stop = try XCTUnwrap(script.range(of: "endCode=(m.code==='not-started'&&!castVideo)?"))
        let before = script[..<stop.lowerBound].components(separatedBy: "} else {").last ?? ""
        XCTAssertEqual(before.trimmingCharacters(in: .whitespacesAndNewlines), "resizeOver();")
    }

    /// 换尺寸 10 秒兜底定时器与窗口大小变化 0.3 秒防抖上报定时器各用各的变量，互不相清：
    /// 两者同在一个函数作用域内，若共用 `var resizeTimer`，换尺寸期间拉动窗口会清掉 10 秒兜底（页面永远停在
    /// 「正在按此屏幕调整画面」），反之新画面到达或收场调 `resizeOver()` 也会清掉 0.3 秒窗口上报。
    func testResizingTimeoutAndWindowResizeDebounceUseDistinctTimers() throws {
        let script = self.script
        func firstCapture(_ pattern: String, in text: String) throws -> String? {
            let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges >= 2,
                let r = Range(match.range(at: 1), in: text)
            else { return nil }
            return String(text[r])
        }

        let resizeBranch = try XCTUnwrap(script.range(of: "if(m.code==='resizing'){"))
        let viewChangedStart = try XCTUnwrap(script.range(of: "function viewChanged(){"))
        let viewChangedEnd = try XCTUnwrap(
            script.range(of: "window.addEventListener('resize',viewChanged);"))

        let adjustingTimer = try XCTUnwrap(
            try firstCapture(
                #"(\w+)\s*=\s*setTimeout\([\s\S]*?,\s*10000\)"#,
                in: String(script[resizeBranch.lowerBound...])),
            "应能找到换尺寸 10 秒兜底定时器的变量名")
        let viewChangedBody = String(script[viewChangedStart.lowerBound..<viewChangedEnd.lowerBound])
        let viewTimer = try XCTUnwrap(
            try firstCapture(#"(\w+)\s*=\s*setTimeout\([\s\S]*?,\s*300\)"#, in: viewChangedBody),
            "应能找到窗口变化 0.3 秒防抖定时器的变量名")

        XCTAssertNotEqual(adjustingTimer, viewTimer, "换尺寸 10 秒定时器与窗口变化 0.3 秒防抖定时器不得共用变量")
        XCTAssertTrue(
            viewChangedBody.contains("clearTimeout(\(viewTimer))"),
            "viewChanged 应只清自己的防抖定时器")
        XCTAssertFalse(
            viewChangedBody.contains("clearTimeout(\(adjustingTimer))"),
            "viewChanged 不得清掉换尺寸 10 秒兜底定时器")
        let resizeOverBody = try XCTUnwrap(
            try firstCapture(#"function resizeOver\(\)\{([^\n]*)\}"#, in: script))
        XCTAssertTrue(
            resizeOverBody.contains("clearTimeout(\(adjustingTimer))"),
            "resizeOver 应只清换尺寸 10 秒兜底定时器")
        XCTAssertFalse(
            resizeOverBody.contains("clearTimeout(\(viewTimer))"),
            "resizeOver 不得清掉窗口变化 0.3 秒防抖定时器")

        // 同一顶层 IIFE 作用域内不允许出现同名顶层 var 重复声明。
        var seenTopLevelVars: Set<String> = []
        let varDecl = try NSRegularExpression(pattern: #"^  var (.+);$"#)
        for line in script.components(separatedBy: "\n") {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = varDecl.firstMatch(in: line, range: range),
                let bodyRange = Range(match.range(at: 1), in: line)
            else { continue }
            var body = String(line[bodyRange])
            for strip in [#"'(?:\\.|[^'])*'"#, #"\{[^{}]*\}"#, #"\[[^\[\]]*\]"#, #"\([^()]*\)"#] {
                body = body.replacingOccurrences(of: strip, with: "", options: .regularExpression)
            }
            for part in body.split(separator: ",") {
                let name =
                    part.split(separator: "=", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })
                else { continue }
                XCTAssertTrue(
                    seenTopLevelVars.insert(name).inserted,
                    "接收页顶层脚本作用域内重复声明了 var \(name)")
            }
        }
        XCTAssertGreaterThan(seenTopLevelVars.count, 20, "应解析出接收页顶层 IIFE 中的 var 声明")
    }

    func testPageIsSelfContained() {
        let html = BrowserReceiverPage.html
        XCTAssertTrue(html.hasPrefix("<!doctype html>"))
        XCTAssertFalse(html.contains("src=\"http"), "不引外部脚本：车机往往没有外网")
        XCTAssertFalse(html.contains("href=\"http"), "不引外部样式")
        XCTAssertTrue(html.contains("rel=\"icon\" href=\"data:,\""), "内联空图标，免得浏览器再请求 /favicon.ico")
        XCTAssertEqual(BrowserReceiverPage.contentType, "text/html; charset=utf-8")
    }

    /// MSE 探测 HEVC 对齐 1080p60 Level 4.1（L123），
    /// WebCodecs 从关键帧里的真实 HEVC SPS（NAL 33）拼出 RFC 6381 串（不再写死 8 位 L123）。
    func testPageProbesHEVCAtLevel123AndParsesRealHEVCSPSCodecString() {
        let script = self.script
        XCTAssertTrue(
            script.contains("video/mp4; codecs=\"hvc1.1.6.L123.B0\""),
            "MSE HEVC 探测应使用 1080p60 对应的 L123")
        XCTAssertFalse(
            script.contains("hvc1.1.6.L93.B0"),
            "不应再使用 720p30 偏松的 L93 探测串")
        XCTAssertTrue(script.contains("function hvcCodec(u8){"), "应按真实 HEVC SPS 计算 codecs 串")
        // 无 H.265 硬件解码的浏览器环境走不到该函数，真浏览器用例直接调用它：口子不能丢。
        XCTAssertTrue(
            script.contains(
                "window.__castlink={hvcCodec:hvcCodec, recover:recover, fail:fail, stats:function(){"))
        XCTAssertTrue(
            script.contains("var codec=(fmt&&fmt.codec==='hvc1')?hvcCodec(firstKey):avcCodec(firstKey);"),
            "WebCodecs 应调用 hvcCodec(firstKey) 而非写死常量")
    }

    /// 默认 `BrowserReceiverSink.http` 保持 1920×1080 H.264；仅显式给超过 1080p 或 H.265 的
    /// `preferred` 时才按需撑开 `capabilities` 与编解码器顺序，确保 `FormatNegotiator` 不截回 1080p/H.264。
    func testBrowserReceiverSinkHttpExpandsCapabilitiesOnlyWhenPreferredAsksForMore() throws {
        let defaultSink = BrowserReceiverSink.http(port: 0)
        XCTAssertEqual(defaultSink.capabilities.maxWidth, 1920)
        XCTAssertEqual(defaultSink.capabilities.maxHeight, 1080)
        XCTAssertEqual(defaultSink.capabilities.codecs, [.h264, .h265])

        let qhdSink = BrowserReceiverSink.http(
            port: 0,
            preferred: NegotiatedFormat(
                width: 2560, height: 1440, fps: 60, videoCodec: .h264, hasAudio: true))
        XCTAssertEqual(qhdSink.capabilities.maxWidth, 2560)
        XCTAssertEqual(qhdSink.capabilities.maxHeight, 1440)
        XCTAssertEqual(qhdSink.capabilities.codecs, [.h264, .h265])

        let uhdHevcSink = BrowserReceiverSink.http(
            port: 0,
            preferred: NegotiatedFormat(
                width: 3840, height: 2160, fps: 60, videoCodec: .h265, hasAudio: true))
        XCTAssertEqual(uhdHevcSink.capabilities.maxWidth, 3840)
        XCTAssertEqual(uhdHevcSink.capabilities.maxHeight, 2160)
        XCTAssertEqual(uhdHevcSink.capabilities.codecs, [.h265, .h264])

        let sourceCaps = SourceCapabilities(
            codecs: [.h264, .h265], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: true)
        let negotiated = try FormatNegotiator.negotiate(
            source: sourceCaps, sink: uhdHevcSink.capabilities)
        XCTAssertEqual(negotiated.width, 3840)
        XCTAssertEqual(negotiated.height, 2160)
        XCTAssertEqual(negotiated.videoCodec, .h265)
    }

    /// 接收页遇到不支持的编码档次或建缓冲失败（WebCodecs `configure` 抛错、MSE `isTypeSupported` 为假、
    /// `addSourceBuffer` 抛错）时，不能只写默认隐藏的技术状态行 `#s`，必须设置 `notice` 并重绘可见卡片，
    /// 同时 WebCodecs 停止在后续每个关键帧上死循环重试。
    func testDecoderOrMSEInitializationFailureShowsVisibleCardInsteadOfWaitingForever() throws {
        let script = self.script
        XCTAssertEqual(
            script.components(separatedBy: "unsupportedCodec:'").count - 1, 2,
            "unsupportedCodec 应提供中英文各一句")
        XCTAssertTrue(
            script.contains(
                "function cannotPlay(reason,detail){ fail(reason); notice=detail||reason; noticeCode=''; render(); }"
            ),
            "应通过 cannotPlay 同时记录错误并更新可见卡片")
        XCTAssertTrue(
            script.contains("}catch(e){ dec=null; cannotPlay('解码器不支持 '+codec, T.unsupportedCodec+codec); }"),
            "WebCodecs 解码器配置失败应显示不可播放卡片")
        XCTAssertTrue(
            script.contains(
                "if(!ok){ cannotPlay('此浏览器的 MSE 不支持 '+codec, T.unsupportedCodec+codec); return; }"),
            "MSE 不支持该编码档次时应显示不可播放卡片")
        XCTAssertTrue(
            script.contains("}catch(e){ cannotPlay('MSE 建缓冲失败 '+codec, T.unsupportedCodec+codec); }"),
            "MSE 建缓冲抛错时应显示不可播放卡片")
        let decodeBody = try XCTUnwrap(script.range(of: "function decodeVideo(u8,isKey,ts){"))
        let guardNotice = try XCTUnwrap(
            script.range(of: "if(notice) return;", range: decodeBody.upperBound..<script.endIndex))
        let setupCall = try XCTUnwrap(
            script.range(
                of: "if(!dec){ if(!isKey) return; setupDecoder(u8); if(!dec) return; }",
                range: decodeBody.upperBound..<script.endIndex))
        XCTAssertLessThan(guardNotice.lowerBound, setupCall.lowerBound, "已宣告无法播放时不再反复重试建解码器")
    }
}
