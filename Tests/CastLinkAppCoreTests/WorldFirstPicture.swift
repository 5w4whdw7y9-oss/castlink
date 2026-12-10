import Foundation
import XCTest

extension World {
    /// 出一帧，并等到这一次投屏「出过画面了」：这一帧真的经过了编排器，记下了 `cast.picture.first`
    /// （`FirstMediaNotes` 记的那一笔——控制器认「出过画面」认的就是它）。每次投屏的头一帧用这个。
    ///
    /// `emitFrame` 只等到编码循环拿到这一帧；快照里的 `.streaming` 也不等第一帧（这里的内容源不是「画面随后才来」
    /// 的那一种）。两样都早于「出过画面」。紧接着就断网、拨钟的用例，那一帧可能还没被取走会话就没了，这一次投屏
    /// 于是算「一幅画面都没出过」：两分钟没连回来不在那里收场、连不上算失败……用例等的事永远不来。
    /// 把 `CastControllerReceiverReturnTests` 的一条单独挤着连跑，1200 遍里这样红过 3 遍（台子的前提没等到，
    /// 不是产品）。
    ///
    /// 等的是「这一笔的条数涨了」，不是「等于 1」：一条用例里会投好几次。同一次投屏的第二帧起不要用它
    /// （那一笔一次投屏只记一回，条数不会再涨）。
    func emitFirstPicture(_ index: Int) async throws {
        let notes = self.notes
        let before = notes.notes(about: "cast.picture.first").count
        try await emitFrame(index)
        try await waitUntil("这一次投屏的第一帧经过了编排器（记下 cast.picture.first）") {
            notes.notes(about: "cast.picture.first").count > before
        }
    }
}
