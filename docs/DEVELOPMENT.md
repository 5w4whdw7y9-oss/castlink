# 开发指南

## 1. 环境要求

本项目使用 Swift Package Manager 构建。协议模块、内容源、接收端、仿真与测试支持 macOS 与 Linux；iPhone 应用需在 Mac 上
使用 Xcode 构建。

| 依赖 | 用途 | 版本 |
|---|---|---|
| Swift 工具链 | 构建、测试、格式化与静态检查（`swift format` 随工具链提供） | 6.0 及以上；已验证 Linux 6.4.x、macOS（Xcode 自带）6.3.x |
| Python 3 | 门禁脚本 `Tools/ci/gate.sh` 及其各项检查 | 3.10 及以上；已验证 3.14。仅使用标准库 |
| bash、`taskset` | 门禁脚本（绑定 CPU 核） | util-linux 自带。门禁脚本仅支持 Linux |
| ffmpeg（含 libx264）、ffprobe | `castlink-preview serve --demo`、浏览器端到端测试、基准测试 | 已验证 8.0.1 |
| Node.js | 浏览器端到端测试（`Tools/browser-e2e`）、`Tools/ci/check-ios-schemes.mjs` | 22 及以上；已验证 24.21。仅使用内置模块 |
| Chrome / Chromium | 浏览器端到端测试；可通过环境变量 `CHROME_BIN` 指定路径 | 已验证 Chrome 154 |
| macOS、Xcode | 构建、签名并安装 iPhone 应用 | 见第 9 节 |

仅执行 `swift build` 与 `swift test` 时，只需 Swift 工具链。

平台差异：

- 苹果平台适配器（`Sources/Adapters/AppleMedia`、`AppleNetworking`）与界面（`Sources/AppUI`）通过条件编译隔离，
  在 Linux 上可以编译，但不包含实际代码。
- iPhone 应用是 `App/` 下的 Xcode 工程，不属于 `Package.swift`。

在 Linux 上安装 Swift（以 swiftly 为例）：

```sh
curl -fsSL https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz -o swiftly.tar.gz
tar xzf swiftly.tar.gz && ./swiftly init --assume-yes
swiftly install latest
```

## 2. 构建与测试

```sh
swift build                                   # 构建
swift test                                    # 运行全部测试
swift format format --configuration .swift-format --in-place --recursive Sources Tests
swift format lint   --configuration .swift-format --strict     --recursive Sources Tests
```

### 2.1 限时运行测试

`Tools/ci/test-with-timeout.sh <秒> <日志> [swift test 的参数…]` 在时限内运行测试：

- 超时时，先将所有测试进程的线程栈写入日志，再结束整个进程树。超时返回 124，否则返回 `swift test` 的退出码。
- 收到 SIGINT / SIGTERM 时同样先输出线程栈，再结束本次启动的进程，退出码为 128 + 信号编号。
- `--skip-build`：跳过构建。测试产物早于源文件时，在日志开头给出警告。
- `--bundles 甲,乙`：整包运行指定的测试包。用例数量较多时应使用该选项；`swift test --filter` 在 Linux 上将匹配到的用例名
  合并为单个参数，数量过多时会超出参数长度上限。
- 日志：上一次的日志改名为 `<日志>.previous`；超时或被中断的日志另存为 `<日志>.timeout-<时间>`、`<日志>.interrupted-<时间>`。
- 启动时如存在此前遗留的测试进程，不予终止；原日志改名为 `<日志>.left-<时间>`，并在新日志开头注明其进程号。

不建议直接使用 `timeout N swift test`：超时只终止 `swift test` 本身，测试进程会残留。

```sh
taskset -c 0-2 Tools/ci/test-with-timeout.sh 900 /tmp/full.log --skip-build
Tools/ci/test-with-timeout.sh 120 /tmp/one.log --skip-build --filter 'StuckSendTests|FrameFeedTests'
Tools/ci/test-with-timeout.sh 600 /tmp/some.log --bundles BinaryPlistTests,CastLinkCoreTests --skip-build
```

自行编写脚本在后台启动测试进程时，需在命令前加 `env --default-signal=QUIT`：shell 会将后台命令的 SIGQUIT 设为忽略，
Swift 运行时因此不会输出线程栈。

### 2.2 门禁

| 命令 | 内容 |
|---|---|
| `Tools/ci/gate.sh <核>` | 全量：清除构建产物后重新构建、lint、登记项核对、全部测试包 |
| `Tools/ci/gate.sh <核> --changed` | 增量：增量构建、lint、登记项核对，仅运行受改动影响的测试包 |

输出的最后一行为结果摘要，包含提交号、测试包数量、通过 / 失败 / 跳过的用例数、耗时与系统负载：

```sh
Tools/ci/gate.sh 0-2 --changed
# gate｜8345845 增量编｜核 0-2｜受影响 11 / 27 个测试包｜1502 过 / 0 败 / 0 跳过（11 个测试包）｜lint 干净｜持锁 26 处｜编译 35 秒、测试 96 秒｜负载 3.1 → 3.4｜01-15 08:00
```

**是否通过以退出码为准。** lint 未通过、登记项增加或测试进程崩溃时，摘要中的失败数可能为 0，但退出码不为 0。

全量门禁的日志位于 `.build/gate/test.log`。全量门禁所做的重新构建等同于：

```sh
rm -rf .build/out/Intermediates.noindex .build/out/Products
swift build --build-tests --disable-automatic-resolution
```

增量构建的限制：公开结构体或枚举的内存布局发生变化（增删成员、增删枚举项）时，依赖它的测试目标可能不被重新编译，
导致运行时按旧布局读取。此类改动应先执行上述重新构建，再运行增量门禁。

**登记项核对。** 下列写法逐处登记，门禁将当前数量与登记文件比对，新增一处即不通过（`Tools/ci/registered.py`、
`Tools/ci/audit-locks.py`）。确需保留的，在同一提交中以 `python3 Tools/ci/registered.py --write <名称>` 更新登记文件。

| 名称 | 写法 | 登记文件 |
|---|---|---|
| — | 持锁区间内唤醒续体、向流写入、取消或启动任务 | `Tools/ci/locks-baseline.txt` |
| `tasks` | 非结构化任务（`Task { }`、`Task.detached`） | `Tools/ci/tasks-baseline.txt` |
| `continuations` | 裸续体（`withCheckedContinuation` 等） | `Tools/ci/continuations-baseline.txt` |
| `skips` | 用例中的 `XCTSkip` | `Tools/ci/skips-baseline.txt` |
| `dir-scans` | 用例中枚举目录 | `Tools/ci/dir-scans-baseline.txt` |
| `clock-waits` | 用例以虚拟时钟上是否存在某定时器作为等待条件 | `Tools/ci/clock-waits-baseline.txt` |
| `poll-advances` | 用例在 `waitUntil` 的条件中推进虚拟时钟 | `Tools/ci/poll-advances-baseline.txt` |

**受影响测试包的计算**（`Tools/ci/affected.py`，`--self-test` 可自检）：

- 改动文件包括主干之后的提交与工作树中未提交的改动；被 `.gitignore` 忽略的文件不计。
- 文件所属目标视为已改动，依赖该目标的全部目标均视为受影响。目标与依赖关系取自 `swift package describe`。
- 测试代码中按文件名引用了被改动文件的测试包同样运行。枚举源码目录的用例登记在 `Tools/ci/source-readers.txt`，
  对应目录下有文件改动时运行该测试包。
- 不属于任何目标、也未被用例引用的文件（脚本、文档等）不触发任何测试包。
- `Package.swift` 或 `Package.resolved` 改动时运行全部测试包。

**工作树检查**（`Tools/ci/tree_checks.py`）：

- `Sources/`、`Tests/` 下不得存在被 `.gitignore` 忽略的文件（`App/` 下检查 `.swift` 文件）。
- 多个工作树共用同一仓库时，任一工作树不得检出主干分支本身。单独克隆的仓库不检查此项。

**主干名称。** `gate.sh`、`affected.py`、`tree_checks.py`、`push-when-green.sh` 从环境变量 `CASTLINK_TRUNK` 读取主干名称，
默认 `origin/main`。`gate.sh --changed` 以它为基准计算改动文件，也可用 `--base <提交>` 另行指定。

**推送。** `Tools/ci/push-when-green.sh <核>` 运行增量门禁，退出码为 0 时才推送到主干；加 `--mac <标识> '<测试类正则>'`
时同时在 Mac 上验证。运行前检查：工作树干净、提交基于主干最新提交、至少领先主干一个提交、没有工作树检出主干分支。
门禁运行期间主干发生变化时不推送，并列出主干新增的提交及其改动的文件。

**跳过用例的规则。** 依赖项缺失（参考数据不可读、监听端口无法建立、测试设施不可用）必须以失败处理，不得跳过。
仅在当前机器确实无法执行时才允许跳过（无配件身份、无非回环地址、仅其他平台支持）。门禁逐条列出实际跳过的用例。
Linux 上的全量运行通常跳过 2 条（`RealMuxServiceTests`，缺少 USB 复用服务）。

**常驻任务的心跳。** 长期运行的循环（跟随主干的自动检查、长时间压测等）应定期更新心跳文件，并在登记目录中放置
`<名称>.loop` 文件（格式见 `Tools/ci/loops-status.sh` 文件头）。登记目录由环境变量 `CASTLINK_LOOPS` 指定，
未设置时依次取 `git config castlink.loopsDir`、`$TMPDIR/castlink/loops.d`。`Tools/ci/loops-status.sh` 列出各循环的状态；
存在超期、心跳文件缺失或登记格式错误时退出码为 1。

**其他工具。**

| 工具 | 用途 |
|---|---|
| `Tools/ci/repeat-under-load.sh` | 在限核、有后台负载的条件下重复运行，用于定位偶发失败 |
| `Tools/ci/stretch-gaps.sh` | 在已标注的并发间隙处插入随机延迟后重复运行 |
| `Tools/ci/check-removable.py <记号> <核>` | 验证可裁剪模块移除后门禁仍通过（见第 6 节） |
| `Tools/ci/check-third-party-notices.py` | 核对 `THIRD_PARTY_NOTICES.md` 与 `Package.resolved` 一致 |

测试均应绑定 CPU 核运行；长时间任务使用 `nice -n 19`，占用不超过 3 个核。

### 2.3 覆盖率

```sh
Tools/ci/test-with-timeout.sh 3000 /tmp/cov-test.log --enable-code-coverage --disable-automatic-resolution
products=$(dirname "$(dirname "$(swift test --show-codecov-path)")")
llvm_cov="$(dirname "$(readlink -f "$(command -v swift)")")/llvm-cov"
"$llvm_cov" report -instr-profile "$products/codecov/default.profdata" \
    $(printf -- '-object %s ' "$products"/*Tests.so) -ignore-filename-regex='(\.build|Tests|Sources/Tools)/'
```

- 输出的 `TOTAL` 行为总覆盖率。Linux 上协议模块与仿真层的行覆盖率约为 97%。
- `swift test --show-codecov-path` 给出的 JSON 只包含单个测试包的数据，需按上述方式对全部测试包重新统计。
- 统计范围为 Linux 上可编译的代码，不含仅苹果平台编译的文件与 `App/`；命令行工具（`Sources/Tools`）已排除。
- 需要逐行数据时，将 `report` 换为 `export -format=lcov`。上述命令仅适用于 Linux。

## 3. 浏览器接收端预览

`castlink-preview serve` 在开发机上运行浏览器接收端，使用与应用相同的管道
（`SessionCoordinator` → `BrowserReceiverSink` → `BrowserHTTPListener`），内容源为 H.264 / H.265 码流。码流不得包含 B 帧。

```sh
swift run castlink-preview serve --demo                  # 由 ffmpeg 实时编码测试图样
swift run castlink-preview serve --demo --fit-window     # 编码尺寸跟随浏览器窗口（不超过 --size）
swift run castlink-preview serve --demo --follow-screen  # 按最先连接的观众的屏幕像素重新开始
swift run castlink-preview serve --h264 a.h264 --loop
swift run castlink-preview serve --h265 a.h265 --loop
swift run castlink-preview serve --demo --viewers-from loopback   # 限制可连接的来源（loopback、same-subnet 或地址列表）
swift run castlink-preview serve --demo --notes          # 将接收端的诊断记录输出到标准错误
# 将桌面实时镜像到浏览器：
ffmpeg -f x11grab -framerate 30 -i :0 -c:v libx264 -preset ultrafast -tune zerolatency \
  -bf 0 -g 60 -pix_fmt yuv420p -f h264 - | swift run castlink-preview serve --h264 -
```

- 页面优先使用 WebCodecs，不可用时回退到 MSE。以局域网 IP 访问属于非安全上下文，Chrome 不提供 WebCodecs，页面自动使用 MSE。
  地址后加 `?decoder=mse` 或 `?decoder=webcodecs` 可强制指定。
- 页面每 2 秒向服务端上报播放状态（解码路径、收到与显示的帧数、音频状态、错误、窗口尺寸与设备像素比）。
  加 `--events-json` 时，服务端按行输出 `{"event":"viewer",…}`。
- `--fit-window`：接收端按在线观众中最大的窗口确定编码尺寸，每次变更输出一条 `{"event":"format",…}`。仅 `--demo` 支持变更尺寸。
- `--follow-screen`：接收端仅依据最先连接的观众（地址带 `?follow=0` 的除外）上报的屏幕像素，命令据此重建编码器并重新开始，
  输出一条 `{"event":"restart",…}`。

### 浏览器端到端测试

```sh
node Tools/browser-e2e/run.mjs                # 全部用例，约 3 分钟
node Tools/browser-e2e/run.mjs --only mse     # 仅运行名称包含 mse 的用例
node Tools/browser-e2e/run.mjs --only demo-1080p60 --demo-seconds 300
```

已知限制：`demo-720p30-mse` 的帧率断言在空闲机器上也可能失败（MSE 路径在 30 帧 / 秒时约显示八成帧）；
机器负载较高时，`demo-*` 的帧率用例返回退出码 3（无法判定）。

## 4. 基准测试

基准脚本位于 `Tools/bench/`，说明与测量结果见 [`Tools/bench/README.md`](../Tools/bench/README.md)。

```sh
Tools/bench/carplay-picture.sh --cores 0-2
```

## 5. 持续集成

`.github/workflows/ci.yml` 目前仅支持手动触发，包含以下作业：

| 作业 | 内容 |
|---|---|
| `test-linux` | 在 `swift:6.1` 容器中构建、测试并执行格式检查 |
| `test-macos` | macOS 上构建与测试 |
| `build-ios` | iOS 模拟器编译 |
| `tsan-sockets` | 套接字适配器的线程检查 |
| `consistency` | 配置一致性检查 |
| `browser-e2e` | 浏览器接收端的端到端测试（Chrome） |

新增库目标后，运行 `node Tools/ci/check-ios-schemes.mjs` 核对 iOS 编译列表。

## 6. 可裁剪模块

实验性模块可整体移除。模块自身的目录登记在 `Tools/ci/removable.txt`；共用文件中属于该模块的代码行以注释记号标出
（单行 `// [裁:记号]`，多行 `[裁:记号 开始]` / `[裁:记号 结束]`）。`Tools/ci/check-removable.py <记号> <核>` 导出当前提交、
按登记删除后在副本中运行门禁。

## 7. 依赖管理

依赖版本锁定在 `Package.resolved`（swift-crypto 3.15.1、swift-asn1 1.7.5）。CI 的构建与测试均带
`--disable-automatic-resolution`，清单与锁定文件不一致时报错。升级依赖应单独提交：执行 `swift package update`，
运行全量测试后提交 `Package.resolved`。

使用 Xcode 构建应用（`Tools/xcode/build-ios.sh`、`deploy-device.sh`）时，Xcode 可能解析到其他兼容版本。

## 8. 苹果平台代码

`App/`、`Sources/AppUI`、苹果平台适配器以及条件编译（`#if canImport(…)`）内的代码不在 Linux 门禁的覆盖范围内，
修改后需在 Mac 上验证：

```sh
swift build --build-tests
Tools/xcode/build-ios.sh        # 针对 iOS 构建应用，不签名
```

在 Linux 上开发并使用远程 Mac 时，可使用 `Tools/ci/mac-candidate.sh <标识> <提交> '<测试类正则>'`：将指定提交推送到远程 Mac，
完成构建、运行指定测试类并构建应用。Mac 的地址通过环境变量 `CASTLINK_MAC_HOST` 或 git 本地配置提供。
多个任务共用同一台 Mac 时，构建与测试经 `Tools/ci/mac-run.sh` 排队执行。

注意事项：

- 针对 iOS 构建前需安装 iOS 平台组件：`xcodebuild -downloadPlatform iOS`。
- 不要在 `xcodebuild` 命令行上覆盖 `SWIFT_ACTIVE_COMPILATION_CONDITIONS`，该设置会同时覆盖依赖包的编译条件。
- 经 SSH 启动的测试进程需保持该 SSH 连接：macOS 15 起，本地网络权限依据该连接放行局域网流量。
- 可用性限制（包的最低版本为 iOS 16 / macOS 13）等仅在苹果平台出现的编译错误，无法在 Linux 上发现。

## 9. 证书与打包

**本仓库不包含任何证书、私钥或构建产物。** 投射车载界面需要 MFi 配件证书及其私钥，由使用者自备。证书有两种提供方式：

| 方式 | 说明 |
|---|---|
| 构建时嵌入 | 编译者提供证书文件，构建出的安装包直接带有证书（9.1 节） |
| 安装后导入 | 安装包不含证书，安装后在应用的「设置 → MFi 证书」中导入（9.2 节） |

### 9.1 构建时嵌入证书

前提：装有 Xcode 并已登录 Apple 账号、具备签名证书的 Mac；通过数据线配对、已开启开发者模式并处于解锁状态的 iPhone。
需在 Mac 本机的终端中运行（首次 `codesign` 需在桌面确认钥匙串授权）。

1. 将以下三个文件放入仓库之外的目录，默认 `~/.mfi-cert`：`certificate.p7b`（证书链）、`leaf.cer`（配件证书）、
   `private.x963`（P-256 私钥）。如需更换目录，在 `App/Signing.local.xcconfig` 中设置 `CASTLINK_IDENTITY_DIR`。
2. 将 `App/Signing.local.xcconfig.template` 复制为 `App/Signing.local.xcconfig`，填写开发团队标识（`DEVELOPMENT_TEAM`）
   与包名前缀（`CASTLINK_BUNDLE_PREFIX`）。
3. 使用 `xcrun xctrace list devices` 查询手机的 UDID，然后运行 `Tools/xcode/deploy-device.sh <UDID>`。
   该脚本完成编译、打包校验、签名、安装与启动。

证书文件缺失、证书与私钥不匹配或证书目录位于仓库工作树内时，打包失败并给出原因；过程中只输出文件名、字节数与问题类型。
证书与私钥类文件（`*.p7b`、`*.cer`、`*.x963`、`*.pem`、`*.key` 等）、`App/Signing.local.xcconfig` 与构建产物均已列入 `.gitignore`。

### 9.2 安装后导入证书

在 `App/Signing.local.xcconfig` 中设置 `CASTLINK_EMBED_IDENTITY = NO`（取值 `YES` / `NO`，默认 `YES`），构建出的安装包不含证书与私钥，
9.1 节的第 1 步可以省略。安装后在应用的「设置 → MFi 证书」中选择证书链与私钥文件，或包含它们的 zip / tar 归档。导入的证书仅保存在本机钥匙串，
不同步、不随备份迁移。

应用「关于」页的「MFi 证书」一行显示证书状态：未导入、已导入、已过期、尚未生效、暂时无法读取或不可用。
嵌入了可用证书的安装包不显示该行。

### 9.3 分发

**使用 `deploy-device.sh` 生成的安装包包含签名描述文件（账号、团队标识与设备标识），带证书的还包含私钥，均不得分发。**

用于分发的安装包应使用 `Tools/xcode/build-ios.sh` 构建（不签名、不含证书）。脚本最后输出一行结果摘要，
退出码为 0 表示构建成功；产物位于 `.build/xcode/DerivedData/Build/Products/`。分发前运行
`Tools/xcode/check-release-package.sh <CastLink.app 的路径>`，安装包内含配件证书或签名描述文件时该脚本返回 1。

仅开发界面时，可在 Xcode 的 iOS 模拟器中运行（打开 `App/CastLink.xcodeproj`，选择 scheme `CastLink`），无需证书；
模拟器不支持投射车载界面。

## 10. 调试启动参数

调试启动参数仅在调试构建中生效（`#if DEBUG`），需经数据线从已配对的电脑启动应用时传入（`Tools/xcode/device-cast.sh`）。
除演示类参数外，每个参数在启动时写入一条诊断记录。参数读取位置：`App/CastLinkApp/CastLinkApp.swift`、
`LiveEnvironment.swift`、`ExperimentalCarPlayRegistration.swift`。

`Tools/ci/check-debug-arguments.py` 检查全部参数仅在 `#if DEBUG` 内读取且均已列入下表；新增或修改参数时须同步更新。

面向使用者的功能应通过设置中的「实验功能」提供开关，见 [EXPERIMENTS.md](EXPERIMENTS.md)。启动参数用于自动化与测试台；
与实验功能同名的参数（`-CastLinkVideoBackpressure`、`-CastLinkQuietWhenSilent`、`-CastLinkCornerMasks`、
`-CastLinkAudioFeedbackV2`、`-CastLinkIgnoreActivation`）优先于设置中的开关。

分类：**甲**——用于截图、演示、自动化与协议对照；**乙**——面向使用者的试验项（多数另有实验功能开关，参数与开关取或）；
**丙**——用于对照或探测。

| 参数 | 作用 | 发布构建是否生效 | 分类 | 模块 | 诊断记录 / 备注 |
|---|---|---|---|---|---|
| `-CastLinkDemo` | 整个 App 跑在演示世界里（虚拟车机，不碰真网络） | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkDemoBluetooth <情形>` | 与 `-CastLinkDemo` 同用：首页「蓝牙听到车机」那一组停在指定的情形上（`heard`/`unnamed`/`reaching`/`pairing`/`asking`/`handing`/`failed`/`pairingFailed`/`tour`；另有 `notHeard`/`notHeardOver`），供模拟器截图 | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkOperate landscape\|portrait\|watch` | 与 `-CastLinkDemo -CastLinkAutoCast easyconn.reverse` 同用：一出画面就自动进整屏操作页并停住，供模拟器截图 | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkSettings top\|experiments\|experimentChoice\|diagnostics\|certificate` | 与 `-CastLinkDemo` 同用：启动即停在设置页顶 / 实验功能二级页 / 三选一页 / 诊断组置顶 / 「MFi 证书」那一组和「关于」置顶，供模拟器截图 | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkDemoCertificate <情形>` | 与 `-CastLinkDemo` 同用：演示世界照指定的 MFi 证书情形答（`bundled` / `missing` / `imported` / `expired` / `unreadable`），不读文件、不碰钥匙串，供模拟器截图 | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkOrientation landscape\|portrait\|roundtrip` | 界面一出来就请系统横屏或竖回（`UIWindowScene.requestGeometryUpdate`），供模拟器截图；横过去后模拟器不会自己转回，需带 `portrait` 或 `simctl erase`。`roundtrip`：起来 15 秒后横过去、再过 15 秒竖回来 | 否（`#if DEBUG`） | 甲 | 界面 / 演示 | 无 |
| `-CastLinkAutoCast <接收端种类>` | 启动后等指定协议接收端出现即自动投（演示模式下也认，供模拟器截图） | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.autocast sink= state=waiting\|starting\|already_casting\|stopping`（演示模式不记） |
| `-CastLinkAutoStopAfter <秒>` | 配 `-CastLinkAutoCast`：开始投屏后过指定秒数自动停（1–3600） | 否（`#if DEBUG`） | 甲 | 苹果平台 | 同上，`state=stopping afterS=` |
| `-CastLinkTestPicture` | 内容源换成测试画面，不投车载界面 | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.testpicture state=on`；收场 `testpicture.summary` |
| `-CastLinkNoEarlySource` | 内容源不先于接收端起来（对照先起与不先起） | 否（`#if DEBUG`） | 甲 | 编排 | `debug.earlysource state=off` |
| `-CastLinkPreview off\|on` | 单进程盖过「首页显示投屏画面」，不写存档（量预览发热对照；演示模式也认） | 否（`#if DEBUG`） | 甲 | 苹果平台 / 界面 | `debug.preview state=off\|on` |
| `-CastLinkWiFiName <名称>` | 单进程盖过车载 Wi‑Fi 名称，不落盘（自动化免手打） | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.wifi_seed status=override secured=`（不记名称和密码） |
| `-CastLinkWiFiPassword <密码>` | 单进程盖过车载 Wi‑Fi 密码，不落盘（不给按开放网络） | 否（`#if DEBUG`） | 甲 | 苹果平台 | 同上 |
| `-CastLinkWiFiFor <键>` | 配名称/密码写入指定接收端钥匙串，或配 `-CastLinkWiFiClear` 只清那一台（键形如 `协议\|身份`） | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.wifi_seed status=saved\|failed\|unavailable\|bad_key secured=`（不记键） |
| `-CastLinkWiFiClear` | 清掉钥匙串存着的 Wi‑Fi（配 `-CastLinkWiFiFor` 清单台，否则清全部；**会删用户数据，测试慎用**） | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.wifi_seed status=cleared\|clear_failed scope=one\|all` |
| `-CastLinkWiFiChannel <0–196>` | 请手机来连时 `0x4301` 报的信道（默认 36） | 否（`#if DEBUG`） | 乙（未进实验组） | 同机源 | 看 `carplay.iap2.session_requested channel=` |
| `-CastLinkWiFiSecurityType <数>` | `0x4301` 报的 Wi‑Fi 安全类型调试覆写 | 否（`#if DEBUG`） | 甲 | 同机源 | 看 `carplay.iap2.session_requested` |
| `-CastLinkHotspotWithWiFi` | 个人热点模式下仍在 `0x4301` 带保存的车机热点凭据（热点路对照） | 否（`#if DEBUG`） | 丙 | 同机源 | `debug.display param=hotspotWithWiFi status=applied value=1` |
| `-CastLinkAudioFeedbackV2` | 音频 `/feedback` 改用浮点 `"sr"` 并附 `"timestampRawNs"` | 否（`#if DEBUG`） | 乙（已进：`audioFeedbackV2`） | 同机源 | `debug.display param=audioFeedbackV2 status=applied value=1`；与实验开关 OR 合并 |
| `-CastLinkVideoBackpressure` | 宿视频队列积压时暂停读回环画面 TCP（上限 1 s + 冷静期 1 s） | 否（`#if DEBUG`） | 乙（已进：`videoBackpressure`） | 同机源 | `debug.display param=videoBackpressure status=applied value=1`；与实验开关 OR 合并 |
| `-CastLinkIAP2LocalAddress <地址>` | `0x4301` 覆写回连地址，不用现挑的 | 否（`#if DEBUG`） | 甲 | 同机源 | `carplay.same_device.local_address kind=other interface=override` |
| `-CastLinkIAP2TransportType <数>` | 配件端点报的传输类型调试覆写 | 否（`#if DEBUG`） | 甲 | 同机源 | 看 `carplay.bridge.started requestedType=` |
| `-CastLinkIAP2ConnectionType <数>` | CoreAccessories 连接类型（2/1）调试覆写 | 否（`#if DEBUG`） | 甲 | 同机源 | 看 `carplay.bridge.started connectionType=` |
| `-CastLinkNoAutoReassociate` | 手机不来连时禁止 App 自动断开重连 Wi‑Fi（对照组） | 否（`#if DEBUG`） | 甲 | 同机源 | 少了 `carplay.iap2.reassociate …` |
| `-CastLinkDropPhoneAfter <秒>` | 首帧后主动挂断手机控制连接（造一次「手机掉了」） | 否（`#if DEBUG`） | 甲 | 同机源 | 看 `carplay.receiver.control event=hungUp` |
| `-CastLinkPhysicalWidthMM <毫米>` | 直接定 `/info` 屏幕物理宽（盖过「屏幕 DPI」算法） | 否（`#if DEBUG`） | 甲 | 同机源 | `debug.display param=physicalMM status=applied\|rejected` |
| `-CastLinkPhysicalHeightMM <毫米>` | 直接定 `/info` 屏幕物理高（盖过「屏幕 DPI」算法） | 否（`#if DEBUG`） | 甲 | 同机源 | `debug.display param=physicalHeightMM status=applied\|rejected` |
| `-CastLinkBrowserSize <宽>x<高>` | 浏览器那一路向手机要的像素（偶数，320–3840 × 320–2160） | 否（`#if DEBUG`） | 甲 | 浏览器接收端 | `debug.display param=browserSize …` |
| `-CastLinkBrowserFollowScreen` | 浏览器接收端按首个观众窗口像素自适应出流 | 否（`#if DEBUG`） | 乙（未进实验组） | 浏览器接收端 | `debug.display param=browserFollowScreen status=on` |
| `-CastLinkBrowserHEVC` | 浏览器接收端改用 H.265 编码 | 否（`#if DEBUG`） | 乙（未进实验组） | 浏览器接收端 | `debug.display param=browserCodec status=applied value=h265` |
| `-CastLinkCarPlayFeatures <逗号隔开>` | 第一段 SETUP 覆写 `enabledFeatures`（默认仅 `viewAreas`） | 否（`#if DEBUG`） | 甲 | 同机源 | `debug.display param=features …` |
| `-CastLinkNoSafeArea` | `/info` 里不带安全区（开 `cornerMasks` 已自动关安全区） | 否（`#if DEBUG`） | 丙 | 同机源 | `debug.display param=safeArea status=applied value=0` |
| `-CastLinkCornerMasks` | `/info` 里要圆角遮罩（同时关安全区） | 否（`#if DEBUG`） | 乙（已进：`cornerMasks`） | 同机源 | `debug.display param=cornerMasks status=applied value=1`；与实验开关 OR 合并 |
| `-CastLinkNoPhysicalSize` | `/info` 里完全不写屏幕物理尺寸（探测用） | 否（`#if DEBUG`） | 丙 | 同机源 | `debug.display param=physicalSize status=applied value=0` |
| `-CastLinkCarMicUplink` | 打开「车机麦克风上行送手机」整条链路（覆盖 Siri 与通话流；单用此参数时不硬请，车机无麦时不适用） | 否（`#if DEBUG`） | 乙（已进：`siriCarMic`，实验开关仅管 Siri 且含硬请） | 同机源 | `debug.display` 与 `debug.microphone` 各记 `param=carMicUplink`；与实验开关 OR 合并 |
| `-CastLinkForwardVoiceAudio` | 通话 / Siri 下行语音解并转给接收端 | 否（`#if DEBUG`） | 乙（已进：`siriCarMic`，实验开关仅管 Siri） | 同机源 | `debug.display param=voiceAudio status=applied value=1`；与实验开关 OR 合并 |
| `-CastLinkPosixSockets` | 传输层换回 `PosixTransportFabric`（对照 `NWTransportFabric` Wi‑Fi 闪断表现） | 否（`#if DEBUG`） | 甲 | 苹果平台 | `debug.network fabric=posix` |
| `-CastLinkNoGoodbyeBeforeLinkLoss` | 踢断 Wi‑Fi 重连前不先让亿连会话正常告别（对照组） | 否（`#if DEBUG`） | 甲 | 亿连 | `debug.network goodbyeBeforeLinkLoss=off` |
| `-CastLinkNoLateClose` | 失败的亿连会话当场关连接、不留晚关（对照组） | 否（`#if DEBUG`） | 甲 | 亿连 | `debug.network lateClose=off` |
| `-CastLinkNoMirrorNudge` | 亿连视频口独断时不关控制口催车机重建（对照组） | 否（`#if DEBUG`） | 甲 | 亿连 | `debug.network mirrorNudge=off` |
| `-CastLinkIgnoreActivation` | 亿连对未激活车机 `0x103B0` 回空 `0x103B1` 放行 | 否（`#if DEBUG`） | 乙（已进：`ignoreActivation`，默认开） | 亿连 | `debug.network ignoreActivation=on`；与实验开关 OR 合并（即使用户手动关闭仍强制开） |
| `-CastLinkQuietWhenSilent` | 亿连连续 2 s 全零静音暂停发音频包 | 否（`#if DEBUG`） | 乙（已进：`quietWhenSilent`） | 亿连 | `debug.network quietWhenSilent=on`；与实验开关 OR 合并 |
| `-CastLinkBLEScan <秒>` | 单次启动强制蓝牙扫描秒数（1–120，仅没在投时） | 否（`#if DEBUG`） | 甲 | 蓝牙 | `debug.ble param=scan why=launch …` |
| `-CastLinkBLEServices <标识,标识>` | 单进程追加按服务号识别车机的蓝牙 UUID | 否（`#if DEBUG`） | 甲 | 蓝牙 | — |
| `-CastLinkBLEConnect` | 单进程连最多两台像车机的蓝牙设备只列 GATT 服务与特征，不读写 | 否（`#if DEBUG`） | 丙 | 蓝牙 | `debug.ble … connects=1`、`ble.gatt` |
| `-CastLinkBLEProbeOnce [手机种类]` | 预约一次 48 小时有效的蓝牙探测（默认只问 `0x30` 能力）；约着时每一轮只有头 8 段拿去探测，之后照平常只听不连 | 否（`#if DEBUG`） | 丙 | 蓝牙 | `debug.ble param=probe state=booked\|pending\|listening\|used\|kept`、`ble.probe` |
| `-CastLinkBLEProbeBuildNet` | 配 `-CastLinkBLEProbeOnce`：预约探测追加发 `0x50` 请车机建网 | 否（`#if DEBUG`） | 丙 | 蓝牙 | `debug.ble param=probe state=booked plan=buildNet` |
| `-CastLinkBLEProbeAlso <服务号[/字节数]>` | 配 `-CastLinkBLEProbeOnce`：随预约持久化额外广播特征（`BluetoothCarHint`） | 否（`#if DEBUG`） | 丙 | 蓝牙 | `debug.ble param=probe … also=`、`ble.seen … hint=1` |
| `-CastLinkBLEProbeCancel` | 取消上述蓝牙探测预约 | 否（`#if DEBUG`） | 丙 | 蓝牙 | `debug.ble param=probe state=cancelled` |
| `-CastLinkLegacyLinkMonitor` | 链路状态监测改用 `NWConnectivityMonitor`（蜂窝网络在线时可能漏检 Wi‑Fi 掉线；默认使用 `NWLocalLinkMonitor`） | 否（`#if DEBUG`） | 丙 | 网络监控 | `debug.link monitor=legacy` |

自动化运行结束后，应不带参数重新启动应用。

## 11. 代码约定

### 11.1 命名

- 避免与标准库或系统类型同名：`TimeSource`（而非 `Clock`）、`TimeSpan`（而非 `Duration`）、`CancelToken`（而非 `Cancellable`）。
- 协议模块、内容源与接收端不得引用苹果平台的 I/O 框架（`Network`、`VideoToolbox`、`CoreBluetooth`），由目标划分在编译期保证。
- `VideoCodec`、`VideoFrame` 定义于 `CastLinkPorts`。在公开函数的默认参数值中使用 `.h264` / `.h265` 时，
  所在文件需 `import CastLinkPorts`。

### 11.2 并发

**取消回调可能获取的锁。** 取消任务时，其取消回调（`withTaskCancellationHandler` 的 `onCancel`、`AsyncStream` 的
`onCancel` / `onTermination`）在调用 `cancel()` 的线程上执行，且该线程此时持有被取消任务的运行时状态锁；唤醒任务
（`continuation.resume`、向流 `yield` / `finish`）同样需要获取该状态锁。若取消回调会获取锁 L，而其他代码在持有 L 时
唤醒续体、向流写入或取消任务，则可能死锁。因此：

- 持锁期间只修改状态，并取出待通知的对象；释放锁之后再执行 `resume` / `yield` / `finish` / `cancel()`。
- 需要保证「修改状态与通知」整体有序时，在外层另加一把仅用于排序的锁，取消回调不获取该锁
  （参见 `ConnectivityBroadcast`、`InMemoryServiceDirectory`）。
- 不在持锁期间启动任务。
- 「调用方须持锁」的辅助函数以 `Locked` 作为名称后缀，以便 `Tools/ci/audit-locks.py` 识别。

回归用例：`CancellationDeadlockTests`、`StopWhileFramesFlowTests`。新增带锁且可能被流或取消回调访问的组件时，
应在 `CancellationDeadlockTests` 中补充用例。

**非结构化任务。** 将逻辑移入单独启动的任务后，原有的两项性质不再自动成立：随调用方的取消而取消；调用返回时已执行完毕。
因此：

1. 优先使用结构化并发（`withTaskGroup` / `withThrowingTaskGroup`）。
2. 确需单独启动任务时，为上述两项性质分别编写用例：在已取消或已停止的状态下进入，断言相应操作未执行；
   并确认依赖「调用后立即生效」的用例仍然成立。
3. 单独启动的任务须有明确的归属：属于哪一次投屏，并在该次投屏结束时取消；等待网络的任务在停止时不等待其结束。
4. 回调中启动任务再回到 actor 时，意图与代次的登记在决定执行时同步完成，不推迟到任务内部。
5. 新增的非结构化任务须登记到 `Tools/ci/tasks-baseline.txt`（见 2.2 节）。

**锁内决定、锁外执行。** 通知、关闭连接与启动任务均在锁外执行，「决定」与「执行」之间存在间隙，其他任务可能插入。
为保证顺序正确：

- 执行所需的对象（待关闭的连接、待撤销的定时器）在锁内决定时一并取出，不在锁外重新读取当前值。
- 属于同一事件的状态在同一步骤内修改；涉及多把锁时按固定顺序嵌套获取。
- 同一事件可能由两个任务分别执行时，在锁内记录「已执行」，后到者跳过。

亿连会话在这些间隙处设有 `Interleaving.at(.名称)` 标注（仅调试构建），测试时可按种子插入随机延迟或指定确定的先后顺序，
用法见 [TESTING.md](TESTING.md)。

### 11.3 本地数据格式版本

发布前不提供跨版本的数据迁移。本地持久化格式由 `AppDataSchema.currentVersion`（`Sources/AppCore/AppDataSchema.swift`）
标识，修改存储格式时将其加一。应用启动时由 `AppDataSchema.prepareStorageOnLaunch` 核对：

- 格式版本缺失或与当前版本不一致时，清除 `AppDataSchema.Category` 所列各类数据（设置、车机记录、钥匙串中的车机热点
  名称与密码、诊断记录、摘要盐）。键值存储中仅清除 `AppDataSchema.ownedPrefixes` 前缀下的键，`keptKeys` 中的键保留。
  清除后写入新的格式版本，并记录 `app.data_reset from= to= cleared=`。
- 某类数据清除失败时，记入 `AppDataSchema.pendingRetryKey`，此后每次启动仅重试这些类别。
- 格式版本一致且无待重试项时，不执行任何操作。
- 用户导入的 MFi 证书不受影响。

新增按车机或全局持久化的存储项时，须分别接入 `CarDataRegistry.Slot` 与 `AppDataSchema.Category`，
键名置于 `ownedPrefixes` 的某个前缀下，并补充相应用例。
