import Foundation

let usage = """
    castlink-preview —— 在这台机器上起浏览器接收端，用浏览器直接看投屏画面（开发/联调用）

    用法：
      castlink-preview serve (--demo | --h264 <文件|-> | --h265 <文件>) [选项]
          起真实的 HTTP + WebSocket 服务，把画面推给浏览器（与产品同一条管道）。
            --demo              用 ffmpeg 现编一路测试图样（带走动的时间码），最省事
            --h264 <文件>       播一个 H.264 Annex-B 基本流文件；加 --loop 循环播放，
                                加 --start-on-viewer 等第一个浏览器连上再从头开播
            --h264 -            从标准输入读实时码流，例如把桌面镜像到浏览器：
                                  ffmpeg -f x11grab -framerate 30 -i :0 -c:v libx264 -preset ultrafast \\
                                    -tune zerolatency -bf 0 -g 60 -pix_fmt yuv420p -f h264 - \\
                                    | castlink-preview serve --h264 -
            --h265 <文件>       播一个 H.265 Annex-B 基本流文件（同样可加 --loop / --start-on-viewer）。
                                浏览器解不了 H.265 时页面会提示，不会硬发
            --port <端口>       默认 8080；0 = 系统分配
            --bind <地址>       默认 0.0.0.0（局域网可见）；只想本机看用 127.0.0.1
            --viewers-from <来源>
                                只收这些来源的连接，别的直接关掉（不给就谁都收）：
                                loopback（本机）、same-subnet（和本机同一个网段的），或者逗号隔开的几个地址
            --fps <帧率>        文件节拍 / 演示帧率，默认 30
            --size <宽x高>      演示图样尺寸，默认 1280x720
            --fit-window        （配 --demo）画面编多大跟着浏览器窗口走：取在线观众里最大的窗口，不超过
                                --size；窗口的宽或高变了两成以上、并且停了 1 秒，就按新尺寸重新编。
                                不给则一直按 --size 编，窗口多大都由网页自己缩放
            --follow-screen     （配 --demo）跟着看的那块屏出流：最先连上的那位观众的窗口是多少屏幕像素，
                                画面就出多少（各边不超过 --size），页面一个画面像素对一个屏幕像素。换尺寸是
                                整条重来一趟（照 App 里控制器的做法），页面这时说「正在按此屏幕调整画面」。
                                地址带 ?follow=0 的观众不算；窗口变了要稳定 2.5 秒、离上一次至少 10 秒
            --tone              同时送一路 440Hz 测试音（验证声音通路；Chrome 里要先点一下屏幕才出声，
                                Safari 17.6 实测不用点）
            --second-tone       再送一路 1320Hz 测试音，标成另一路声音（24kHz 单声道，和 --tone 那一路的格式
                                不一样）：验证几路声音同时来时各放各的、谁也不断
            --tone-bursts <包数> （配 --tone）那一路不是到点就送，而是每攒够这么多包（20ms 一包）一起送：
                                真手机的媒体声音就是成批来的（约 0.4 秒一批）。20 就是 0.4 秒一批
            --tone-late <毫秒>   （配 --tone-bursts）每四批里有一批晚这么多毫秒才送：摆「下一批晚到了」，
                                验接收页给这一路留的余量够不够、会不会自己加
            --tone-late-after <秒>  （配 --tone-late）开头这么多秒里不晚：先让页面按准点的批排好，再开始晚
            --tone-media        （配 --tone）那一路标成「高质量的那一路」——真手机的媒体声音走的就是它，
                                接收页给它起排时留的余量比别的路多
            --tone-burst-spread <毫秒>  （配 --tone-bursts）一批里的包前后散开这么久再送完（真手机一批散在
                                二十几毫秒里），验接收页还认不认得出这是成批来的
            --keyframe-on-request  （配文件输入）有人要关键帧，就跳到码流里往后最近的那个关键帧接着播
                                （到头绕回开头）：演真手机那种「平时很久才有一个关键帧、一要就来一个」
            --page-version <记号>  问候里报给接收页的「页面是哪一版」换成这个（平时是页面自己的记号）：
                                摆「App 更新过、浏览器里开着的那一页还是旧的」，页面应自己重新载入一次
            --events-json       把监听端口、每帧发出时刻、触控、观众自报的播放情况等事件按行以 JSON
                                打到标准输出（自动化用）
            --notes             接收端「记一笔」的每一笔原样打到标准错误（`[记一笔] 主题 键=值 …`）——和手机上的投屏记录
                                里是同一些主题、同一些键：到真手机上要看哪几笔，先拿它在本机预演一遍

      castlink-preview easyconn [选项]
          把亿连**发送端**（手机侧）对着可达的 EasyConn 接收端（实车，或运行在模拟器里的接收端）跑。
          亿连 = 车机反连手机：本工具监听 10922/10711/10710、向车机发邀请。
          源默认是按**协商出的尺寸**用 ffmpeg 现编的真实 H.264（测试图样，每 2 秒一个 IDR）。
            --car <ip:port>     接收端邀请端点，默认 127.0.0.1:10930（若连本机模拟器接收端，可先配置端口转发）
            --listen <地址>     反连监听地址，默认 0.0.0.0（接收端经可达主机地址反连回本机）
            --profile <名>      x264 profile：baseline（默认）/ main / high
            --synthetic         不用 ffmpeg，改发合成关键帧（真实 SPS + 占位 IDR 片）：
                                只验证分帧与首帧校验，真解码器解不出画面
            --tone              同时送一路 1kHz 测试音（48kHz 立体声裸 PCM）验网络音频通路
            --second-tone       再送一路 1320Hz 测试音，标成另一路声音（24kHz 单声道）：验两路声音在车机上
                                各放各的、互不变调。可以单独用，也可以和 --tone 一起用
            --tone-switch-after <秒>  --tone 那一路放这么多秒之后换成另一档（660Hz、44.1kHz 立体声）：
                                验同一种声音类型上换格式时先停、再重新声明
            --tone-silence <起-止>  --tone 那一路在这一段里（秒，比如 10-40）换成全是零的包，照常 20ms 一包送：
                                手机什么都不放的时候系统交来的就是这样的声音
            --no-prompts-while-displaced 车机报「声音永久让给了别的音源」（0x10460 4145）之后，播报那一路
                                （--second-tone）也和音乐一起停（对照用）。不带它是产品现在的做法：播报照发、
                                音乐停着——看的是车机别的应用被压低还是被打断、播报停了它恢复不恢复
            --ignore-activation 未激活车机发校验（0x103B0）时回一句空「收到」、不回「不支持」，
                                让车机等待、投屏照常（App 实验功能默认开；本命令行工具需显式开启以作对照）。只动
                                0x103B0、不动 0x103E0；车机载荷不读不记。回了空记 easyconn.license.ignored。
            --quiet-when-silent 没声音时不发全零（产品默认不开，只在这个工具里能开）：一路声音连着 2 秒全是零，
                                就停发、告诉车机这一种放完了；第一个不是零的包到了重新声明、垫起步的那一段再发。
                                配 --tone --tone-silence 量停发期间车机报不报错、重新响时头一个音吃没吃。
                                记录看 easyconn.audio.quiet 和收场的 easyconn.audio.totals（多 quiets / unsent 两项）
            --h264 <文件>       不现编，播一段现成的 H.264 Annex-B 码流：按 --fps 的节拍发，播完从头再来，
                                发满 --frames 帧结束（--loop 写不写一样）。真内容的帧有大有小，现编的测试图样
                                每幅差不多大——队列、弱网、「跟不上时慢在哪一头」要拿这种码流验。码流的尺寸要和
                                车机协商出来的一样（如宽屏半屏 1904×672），不一样的宿不发。配
                                --keyframe-on-request 时，被要关键帧就跳到码流里往后最近的那个关键帧接着播；
                                码流里的关键帧别太密（隔 2 秒以上）——队里老排着一个更新的关键帧时宿只跳不清，
                                「跟不上」那几笔就不出了（真手机是不要就不给关键帧的）
            --sim-car           对端换成进程内的虚拟车机，走内存传输，不占用任何端口；结束时报
                                虚拟车机收到的视频帧数与音频包数。不是真解码器，也没有真实网络。
                                不能和 --car / --listen 一起用
          弱网试验用，不给就是原来的行为：
            --bitrate <kbps>    给编码器设码率和缓冲上限。不给则不限码率（测试图样下可达约 10 Mbps）
            --keyframe-on-request
                                应请求补关键帧（靠重启编码器模拟，两个关键帧至少隔 500ms）。
                                不给则只有预定的关键帧
          按指定编码参数摆码流用（如基线档、每秒一个关键帧、封顶 150%），不给就是原来的行为：
            --keyframe-interval <秒>
                                预定的关键帧隔几秒一个，默认 2
            --bitrate-ceiling <百分比>
                                码率封顶到平均码率（--bitrate）的百分之多少，默认 100；
                                是 x264 漏桶的流入速率，桶深仍是平均码率的四分之一秒
            --prefetch <N>      宿领先车机多少帧主动推（产品默认值见 EasyConnReverseSink）
            --max-depth <N>     宿的待发队列积压到多少帧就清队
            --max-age-ms <N>    队头滞留超过多久就清队；0 表示不按时间清
          「停止后马上再投」试验用（车机断开后的 100ms 里对邀请只应答、不反连）：
            --recast <ms>       源发完、会话收尾后隔这么多毫秒，在同一个进程里对同一台车机再投一次，
                                两次各报「发起后多久连上、多久开始出帧」。不给则只投一次
            --invite-cooldown-ms <N>
                                同一台车机上一次会话收尾后不满这么久不发邀请；0 表示不留冷却
            --invite-retry-ms <N>
                                邀请被应答后这么久没有反连就重发邀请；0 表示不重发
                                （两个都不给就用产品默认值，见 EasyConnReverseSink）
            --only-invited-callbacks
                                反连只认被邀请的那个地址：别的地址连进三个监听口的连接关掉并记一笔
                                （产品的组合根对车机这条路是开着的；不给则不核对）
          判活的试验开关（只在这个工具里有；量「不动手的话卡住的口多久自己缓过来」用，两个只能给一个）：
            --liveness-off      整个判活都关掉：哪条口多久没动静都不重建画面口、不重连，业务口第二条上的
                                心跳也不发。车机自己约 10 秒收不到东西会拆会话，那时照常按断线处理
            --video-stall-ms <N>
                                画面口静默多久才判它卡住（产品是 5000）。只挪这一个门槛：控制口、业务口的
                                门槛和 6 秒的绝对时限照旧，所以给到 6000 以上的那部分不起作用
          把「CarPlay → 车机」这条路放到车机面前（没有真手机时）：
            --via-carplay       画面先经进程里的虚拟手机（开流单独发参数集、关键帧剥掉参数集）送进产品的
                                CarPlay 接收端，接收端补齐后再给亿连。接收端记的
                                carplay.receiver.* 照样打到日志里。建议配 --keyframe-on-request
            --carplay-bare      对照，和 --via-carplay 一起给：接收端补在关键帧前面的参数集，交给亿连之前
                                又剥掉——没有那个修复时车机收到的样子
          用车机的麦克风（没有真手机时把整条路走一遍），和 --via-carplay 一起给：
            --car-mic           虚拟手机向车要麦克风的声音（真手机叫 Siri、打电话时会要）：接收端认出来，
                                编排器请车机开录，车机的声音切成 20 毫秒一块交给接收端，接收端封好送到
                                虚拟手机。虚拟手机拆开核对（先后、块长），日志里报收到多少包、音量多大。
                                记录看 carplay.receiver.microphone / session.microphone / easyconn.mic
            --car-mic-type <t>  speechRecognition（Siri，默认）或 telephony（电话）
            --car-mic-rate <N>  手机要的采样率：8000 / 16000（默认）/ 24000 / 32000 / 48000，单声道 PCM
            --car-mic-after <秒>
                                虚拟手机打通之后过多久要（默认 3）
            --car-mic-for <秒>  要多久之后不要了（默认一直要到结束）
            --car-mic-again <秒>
                                不要了之后隔多久再要一轮（配 --car-mic-for；默认只要一轮）
            --car-mic-dump <文件>
                                虚拟手机收到的声音存成 WAV（单声道 16 位），拿去听、拿去量
            --car-mic-anyway    车机在握手里说它没有麦克风（supportMic 是假）也照请它录。不给就和产品一样：
                                不请，记 easyconn.mic state=unsupported。测试台的车机报没有、请它录它照录，
                                要在测试台上走录音这条路就带上它
          声音的「停 / 恢复」（界面上那两个动作），配 --tone 用：
            --audio-script <脚本>
                                到点做「停声音」「恢复声音」（编排器的 pauseAudio() / resumeAudio()）。
                                写法 pause@5,resume@10，数字是从这次投屏发起算起的秒数。
                                往上报的声音情况每变一次都会打到日志里
            --audio-off         这次投屏照「投屏时传输声音」关着开的投走：声音一包不往车机发，连成、整条会话
                                重建之后请车机切到蓝牙音乐（0x20210，记 easyconn.bluetooth.acquire）
                                声音被车机切走、或被关掉之后，编排器自己的重连（--reconnects）不会让新会话
                                出声；--retries 的重来算新的一次投屏，照常出声
          自动重连的参数（不给是编排器的默认值：最多 3 次、退避 200ms、不翻倍）：
            --reconnects <N>    会话出错后最多连续重连几次
            --backoff-ms <N>    第一次重连前等多久
            --backoff-cap-ms <N>
                                给了它，退避每次翻倍、到这个值封顶（产品用 8 次 / 250 / 5000）
          只能和 --sim-car 一起用（进程内的链路模型：没有丢包、乱序和 TCP 行为）：
            --link-rate <kbps>  「手机 → 车机」视频连接的速率上限
            --link-rtt <ms>     往返延迟（两个方向各加一半）
            --dump <路径>       把虚拟车机收下的码流写成 Annex-B 文件，可交给 ffmpeg 独立解码
            --sim-car-size <宽x高>
                                虚拟车机向手机要多大的画面，默认 1908x672（宽屏半屏）；例如整屏 4032x756
            --sim-car-script <脚本>
                                虚拟车机到点做一件事，数字是从这次投屏发起算起的秒数：
                                resize@6:1280x720 在当前会话里再发一次视频配置（会话中途改尺寸）；
                                reconnect@4:1280x720 断开当前会话，下一条会话按新尺寸来（配 --reconnects）；
                                background@4 司机切到别的界面（车机关掉视频口、控制口，业务口留着）；
                                foreground@10 司机切回来（车机把两条口连回来；foreground@10:1280x720
                                是回来时换了一档布局）；
                                rebuild@6:2000 车机不报前后台，关掉画面的两条口、2000 毫秒后重新连
                                （来电时把投屏挪到另一块屏那种走法）。
                                几项用逗号隔开。结束时报每次应答的尺寸和此后收到的关键帧各是什么尺寸，
                                以及车机应用被手机的邀请拉回前台的次数（应为 0）
            --fps <帧率>        源帧率，默认 30
            --max-fps <帧率>    向车机声明的能力上限（协商用），默认 30
            --frames <N>        每次会话发多少帧后结束，默认 1800
            --retries <N>       会话中断/邀请被拒后重新邀请的次数，默认 0（直接以非零退出）
            --retry-delay-ms    两次邀请之间的间隔，默认 1000

      castlink-preview easyconn-car [选项]
          easyconn 的本机对端：把仓库里的虚拟亿连车机跑在真实 TCP 上，自检发送端 harness。
          不是真解码器，只实现协议的分帧（4 字节长度 + 裸 Annex-B）和首帧 SPS 尺寸校验。
          它占用亿连的固定端口；同一台机器上有人在用真接收端时，改用 easyconn --sim-car。
            --invite <ip:port>  监听邀请的端点，默认 127.0.0.1:10930
            --phone <地址>      反连的手机地址，默认 127.0.0.1
            --width/--height    车机请求的尺寸，默认 1908×672（非 16 对齐，触发对齐应答）
            --pulls <N>         收满多少帧算通过，默认 60
            --timeout <秒>      默认 30；超时或有帧被首帧校验拒收则以非零退出
            --dump <文件>       把收下的 Annex-B 码流写出来（可交给 ffprobe / ffmpeg 独立解码）

      castlink-preview bench [--frames 3000] [--key-bytes 200000] [--delta-bytes 20000]
          量浏览器接收端服务端每帧的开销（不含网络与浏览器解码），走与产品相同的管道。
          请用发布构建：swift build -c release --product castlink-preview

      castlink-preview bench-carplay --h264 <码流> [--chunk 65536] [--repeat 1] [--stage unpack|source|sink|parts]
          量车载界面这条路上画面每帧的开销：从画面口收到字节到这一帧交给接收端，分三段（只有解包 /
          内容源整段 / 再经编排器到接收端）。整套跑法（现编 1080p60 码流、发布构建、分配计数、找热点）
          在 Tools/bench/carplay-picture.sh。

      castlink-preview bench-easyconn --h264 <码流> [--repeat 1] [--stage frame|session]
          量亿连宿发送路径上画面每帧的开销：从会话的 send 收到一帧到它的字节被对面取走，分两段（只有
          整理成线上的样子 / 会话整段）。对面是一台只会握手和拉帧的车机（内存网络）。整套跑法在
          Tools/bench/easyconn-send.sh。

      castlink-preview mux <输入.h264> <输出.mp4> [--fps 30]
          把 H.264 Annex-B 基本流离线复用成 fragmented MP4（浏览器 MSE 路径收到的同一份字节），
          可用 ffprobe / 播放器独立检查。
    """

var rawArguments = Array(CommandLine.arguments.dropFirst())
guard let command = rawArguments.first else {
    log(usage)
    exit(2)
}
rawArguments.removeFirst()

do {
    switch command {
    case "serve":
        try await ServeCommand.run(rawArguments)
    case "easyconn":
        try await EasyConnCommand.run(rawArguments)
    case "easyconn-car":
        try await EasyConnCarCommand.run(rawArguments)
    case "mux":
        try MuxCommand.run(rawArguments)
    case "bench":
        try await BenchCommand.run(rawArguments)
    case "bench-carplay":
        try await CarPlayBenchCommand.run(rawArguments)
    case "bench-easyconn":
        try await EasyConnBenchCommand.run(rawArguments)
    case "help", "-h", "--help":
        print(usage)
    default:
        throw ToolError("未知子命令：\(command)\n\n\(usage)")
    }
} catch {
    log("错误：\(error)")
    exit(1)
}
