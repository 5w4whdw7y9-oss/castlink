# 多媒体键（切歌、播放暂停）怎么到手机

方向盘、面板上的「下一首 / 上一首 / 播放暂停」有两个来路，走哪一条取决于「投屏时传输声音」开没开：

| 声音怎么走 | 按键经哪条路 | 手机上谁处理 |
|---|---|---|
| 不经投屏（设置里关掉「投屏时传输声音」，声音走车机蓝牙音乐） | 车机蓝牙的 AVRCP，不经过投屏这条连接 | 手机系统的「正在播放」那个 App（就是车机蓝牙在放的那一路） |
| 随投屏（开着），车机声音从亿连这条连接放 | 车机把它当自己的按键，经 `0x10350`（`btnEvent`）报给投屏 | 本 App → 车载界面（`InputEvent.key` → CarPlay 的多媒体键） |

第二行就是「声音不走蓝牙时切不了歌」的位置：车机把按键报过来了，手机这一侧有两处会把它丢掉。

第一行也不一定通：投屏期间本 App 在放那段保活用的静音（`LiveKeepAlive` → `SilenceLoopPlayer`），
拿着播放会话；系统派 AVRCP 时派给「正在播放」的那个 App，可能就是本 App。本 App 不接
`MPRemoteCommandCenter`，这些键按下去就什么都不发生——**两条通道一起哑**，正是「方向盘怎么按都不切歌」的样子。
所以这一版两条都接：投屏这条补「只发按下/抬起」的车机，系统这条补 `MPRemoteCommandCenter`。

## 链路

```
车机 0x10350 (JSON {code,type,channel})
  → EasyConnReverseSink.buttonInput
  → EasyConnButton.PressDetector（多媒体键的报法归一）
  → EasyConnButton.inputEvent（键码 → KeyEvent.Key）
  → EasyConnButton.Debounce（同一个键 500 毫秒内只算一次）
  → InputEvent.key
  → SessionCoordinator → 内容源 CarPlayLoopbackSource.inject
  → hidSendReport（media HID，消费控制页）
  → 车载界面里的「正在播放」那个 App 换歌
```

另一条（声音经车机蓝牙音乐时不经过投屏，但手机仍可能收到 AVRCP）：

```
系统 MPRemoteCommandCenter（App 是「正在播放」时才会派过来）
  → App/CastLinkApp/LiveMediaKeys
  → CastController.sendMediaKey
  → 同一条 InputEvent.key 链
```

## 这一版改了什么

1. **只发「按下、抬起」的车机**（方向盘上的多媒体键常见）。`inputEvent(from:)` 只认点按，这类车机的按键
   进来就被挡掉。`EasyConnButton.PressDetector` 把抬起补成一次点按：只发按下/抬起的车机从抬起那一下起算数；
   按下/抬起/点按三样都发的车机照旧一次（紧跟在抬起后面的那一下点按算重复，`duplicateWindow` 800 毫秒）。
   只管多媒体键（`PressDetector.codes`：4160/4161/4162/4163/4164/4167），主页、返回、焦点旋钮、音量不变。
2. **系统媒体键接管**。`LiveMediaKeys` 接上 `MPRemoteCommandCenter` 的六个命令，收到的都转成一次多媒体键
   送给正在投的那一路（`CastController.sendMediaKey`）。App 没接这一层时，系统把这些键派过来也是空响。
3. **可查的记录**。一次会话记头 8 笔 `easyconn.button.event`（键码、报法、送上去没有），
   另有 `app.mediaKeys`（接上）、`app.mediaKey`（收到哪个命令、送成没有）、`cast.mediaKey`（送进投屏的键与
   这一次声音走哪边）。

## 现场怎么判断是哪一处

打开 App 的「设置 → 诊断记录」（`Application Support/Diagnostics/app.jsonl`），按车里按键，看有没有这几笔：

- 一笔 `easyconn.button.event` 都没有、`app.mediaKey` 也没有：**两条路都没把按键送到手机**。车机把自己的方向盘
  键交给了本机音源（面板上按得动、投屏里不动的那种）。手机侧没有能拦的地方了：只能在车机的「方向盘学习 /
  按键映射」里换绑，或者把声音改走车机蓝牙音乐、让车机自己那一路去切。
- 有 `outcome=pressed`（只有按下）而没有 `sent`：报法里没有点按——这一版已经在抬起时补上；若补完仍旧没有，
  把这几笔的 `code`、`type` 报出来，补进 `PressDetector.codes` 或 `inputEvent` 的映射表即可。
- 有 `outcome=unmapped`：键码没有对应的语义（映射表里没有这一格），同样把 `code` 报出来。
- 有 `outcome=debounced`：同一秒里来了两下，被 500 毫秒的防抖挡掉了。
- 有 `app.mediaKey delivered=yes`：走的是系统媒体键那条路（声音不经投屏时常见），已经送进车载界面。

## 还没做的

- 亿连的「正在播放」下行（`0x202B0` musicInfo + `0x20450` 封面）在 App 运行时还没接：车载界面里的曲名、
  歌手、封面不会到车机屏上（协议与仿真已就绪，缺一个 CarPlay 侧的「正在播放」数据源）。
- 车载界面里的「正在播放」信息还没有从 CarPlay 这一侧读出来（`CarPlayLoopbackSource.updateNowPlaying`
  只在仿真与用例里被驱动）。
- 车机自己那一条「媒体栏上一首/下一首」按的是它自己的播放器；要它去操作投屏里的播放器，得先把上面两样接上。