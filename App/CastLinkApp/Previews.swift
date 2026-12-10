#if DEBUG
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 每个定格场景一份预览，跑的是真的控制器（`DemoWorld.freeze(at:)`，虚拟时钟不走，状态停在那一刻）。
struct CastLinkPreviews: PreviewProvider {
    static var previews: some View {
        ForEach(DemoScene.allCases, id: \.self) { scene in
            ScenePreview(scene: scene, copy: .chineseSimplified)
                .previewDisplayName(scene.rawValue)
        }
        ScenePreview(scene: .casting, copy: .english)
            .preferredColorScheme(.dark)
            .previewDisplayName("casting · English · dark")
        ScenePreview(scene: .firstLaunch, copy: .chineseSimplified, onboarding: true)
            .previewDisplayName("第一次打开")
        ScenePreview(scene: .casting, copy: .chineseSimplified, route: .details)
            .previewDisplayName("详情 · 投屏中")
        ScenePreview(scene: .failedUnreachable, copy: .english, route: .details)
            .previewDisplayName("details · failed · English")
        ForEach([DemoScene.carNearby, .casting, .failedUnreachable], id: \.self) { scene in
            ScenePreview(scene: scene, copy: .chineseSimplified)
                .landscape()
                .previewDisplayName("横放 · \(scene.rawValue)")
        }
        ScenePreview(scene: .firstLaunch, copy: .chineseSimplified, onboarding: true)
            .landscape()
            .previewDisplayName("横放 · 第一次打开")
    }
}

extension View {
    /// 横放：手机在车里多半横着夹在支架上。
    @ViewBuilder fileprivate func landscape() -> some View {
        #if os(iOS)
        previewInterfaceOrientation(.landscapeLeft)
        #else
        self
        #endif
    }
}

@MainActor
private struct ScenePreview: View {
    let scene: DemoScene
    let copy: CastCopy
    var onboarding = false
    /// 停在投屏标签里推进去的这一页上。
    var route: CastRoute?
    @State private var world: DemoWorld?
    @State private var model: CastViewModel?

    var body: some View {
        Group {
            if let model {
                CastLinkRootView(model: model)
            } else {
                ProgressView()
            }
        }
        .task {
            guard model == nil, let world = try? await DemoWorld.freeze(at: scene) else { return }
            let defaults = onboarding ? UserDefaults(suiteName: "CastLinkPreviewOnboarding") : nil
            defaults?.removeObject(forKey: CastViewModel.onboardedKey)
            let viewModel = CastViewModel(
                controller: world.controller, initial: await world.controller.snapshot, copy: copy,
                browserReceiverPort: DemoWorld.browserReceiverPort,
                manualProtocols: DemoWorld.manualProtocols,
                defaults: defaults, carWiFi: InMemoryCarWiFiStore())
            let path: [CastRoute] = route.map { [$0] } ?? []
            viewModel.castPath = path
            self.world = world
            model = viewModel
        }
    }
}
#endif
