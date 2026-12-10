#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkPresentation
import SwiftUI

/// App 的根视图：第一次打开先是引导，之后是投屏 / 设置两栏。组合根建好 `CastViewModel` 后把它交给这里。
@MainActor
public struct CastLinkRootView: View {
    @ObservedObject private var model: CastViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsManualEntry = false

    public init(model: CastViewModel) {
        self.model = model
    }

    public var body: some View {
        ZStack {
            if let onboarding = model.onboarding {
                OnboardingView(model: model, onboarding: onboarding)
            } else {
                tabs
            }
            // 在预览上操作车载界面的那一页：开着时盖住下面整个界面
            PreviewOperationLayer(model: model)
        }
        .modifier(PreviewOperationChrome(screen: model.previewOperationScreen))
        .task {
            model.start()
            model.noteAppearance(dark: colorScheme == .dark)
            switch scenePhase {
            case .active: model.noteLaunchScene(foreground: true)
            case .background: model.noteLaunchScene(foreground: false)
            case .inactive: model.noteInactiveLaunch()
            @unknown default: break
            }
        }
        .onChange(of: colorScheme) { scheme in model.noteAppearance(dark: scheme == .dark) }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                model.sceneBecameActive()
                // 在后台时系统按日落切了深浅色，回到前台才知道
                model.noteAppearance(dark: colorScheme == .dark)
            case .background: model.sceneEnteredBackground()
            default: break
            }
        }
    }

    private var tabs: some View {
        let copy = model.copy
        return TabView(selection: $model.tab) {
            NavigationStack(path: $model.castPath) {
                HomeView(model: model, showsManualEntry: $showsManualEntry)
                    .navigationDestination(for: CastRoute.self) { route in
                        switch route {
                        case .details: CastDetailView(model: model)
                        case .receiverDetails(let id): CastDetailView(model: model, receiverID: id)
                        case .carDetails(let key): CastDetailView(model: model, carKey: key)
                        }
                    }
            }
            .sheet(isPresented: $showsManualEntry) {
                ManualConnectionSheet(model: model)
            }
            .tabItem { Label(copy.tabCast, systemImage: "airplayvideo") }
            .tag(CastTab.cast)
            NavigationStack(path: $model.settingsPath) {
                SettingsView(model: model)
                    .navigationDestination(for: SettingsRoute.self) { route in
                        switch route {
                        case .experiments: ExperimentsPage(model: model)
                        case .experimentChoice(let id): ExperimentChoicePage(model: model, id: id)
                        }
                    }
            }
            .tabItem { Label(copy.tabSettings, systemImage: "gearshape") }
            .tag(CastTab.settings)
        }
        .sheet(isPresented: $model.showsWiFiEditor) {
            WiFiEditorSheet(model: model)
        }
        .sheet(isPresented: $model.showsAddCar) {
            AddCarSheet(model: model)
        }
        .modifier(CertificateFilePicker(model: model))
    }
}
#endif
