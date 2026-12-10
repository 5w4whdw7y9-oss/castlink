import CastLinkCore
import CastLinkPorts
import Foundation

#if canImport(MediaPlayer)
import MediaPlayer
#endif

#if canImport(UIKit)
import UIKit
#endif

/// 系统的媒体键接进正在投的那一路：下一首、上一首、播放/暂停、播放、暂停、停止。
///
/// 声音随投屏送到车机（不经车机蓝牙音乐）时，车机不把方向盘的切歌键交给投屏这条连接：按键到的是手机，
/// 由系统派给「正在播放」的那个 App。投屏期间那个 App 就是本 App——保活的那段静音拿着播放会话
/// （`LiveKeepAlive` → `SilenceLoopPlayer`），系统因此把本 App 当成正在放音的那一个。App 不接
/// `MPRemoteCommandCenter` 的话，这些键按下去就没有任何一件事发生，正是「声音不走蓝牙时切不了歌」。
///
/// 接上之后，收到就转一次多媒体键送给车载界面（`CastController.sendMediaKey`），和车机自己报来的按键
/// 走同一条路。没在投的时候系统不会把这些键派过来；万一派来了，控制器那一头什么都不做，只记一笔
/// `cast.mediaKey`（`cast.mediaKey` 没记 = 没送出去）。
@MainActor
final class LiveMediaKeys {
    /// 送一次多媒体键：真的送进投屏了为 true。
    private let send: @Sendable (KeyEvent.Key) async -> Bool
    private let notes: (any DiagnosticNotes)?
    private var installed = false

    init(send: @escaping @Sendable (KeyEvent.Key) async -> Bool, notes: (any DiagnosticNotes)?) {
        self.send = send
        self.notes = notes
    }

    /// 接上系统媒体键。只接一次：接两遍的话一下按键会送两遍（切两首）。
    func start() {
        guard !installed else { return }
        installed = true
        #if canImport(MediaPlayer)
        let center = MPRemoteCommandCenter.shared()
        add(center.nextTrackCommand, .next, command: "nextTrack")
        add(center.previousTrackCommand, .previous, command: "previousTrack")
        add(center.togglePlayPauseCommand, .playPause, command: "togglePlayPause")
        add(center.playCommand, .play, command: "play")
        add(center.pauseCommand, .pause, command: "pause")
        add(center.stopCommand, .stop, command: "stop")
        #if canImport(UIKit)
        // 锁屏和耳机线控走的是这一条老路，一起接下来（不接的话它们在部分机型上派不到上面的命令）。
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        notes?.note("app.mediaKeys", ["state": "installed"])
        #endif
    }

    #if canImport(MediaPlayer)
    /// 接一个命令：收到就送一次，当场给系统一个答复（送是异步的，答复只能先给「收到了」）。
    ///
    /// 答复不按「投没投」分：没在投的时候系统本来就不会把这些键派过来；派来了也只是控制器那一头不动，
    /// 记录里有 `app.mediaKey delivered=no` 和 `cast.mediaKey` 的空缺可查。
    private func add(_ command: MPRemoteCommand, _ key: KeyEvent.Key, command name: String) {
        command.isEnabled = true
        let send = self.send
        let notes = self.notes
        command.addTarget { _ in
            Task {
                let delivered = await send(key)
                notes?.note("app.mediaKey", ["command": name, "delivered": delivered ? "yes" : "no"])
            }
            return .success
        }
    }
    #endif
}