import SwiftUI

@main struct ScrollStitchApp:App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
#if canImport(ScreenCaptureKit)
    @UIApplicationDelegateAdaptor(ScrollAppDelegate.self) private var delegate
#endif
    init() {
        WorkdayAlarmBackground.register()
#if canImport(ScreenCaptureKit)
        ScrollBackground.register()
#endif
    }
    var body:some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
#if canImport(ScreenCaptureKit)
                ScrollCaptureHome().tabItem {Label("滚动截图",systemImage:"viewfinder")}.tag(0)
#else
                NavigationStack {
                    ContentUnavailableView("请在真机使用滚动截图",systemImage:"iphone",
                        description:Text("模拟器不提供屏幕共享。请使用 iOS 27 或更高版本的 iPhone。"))
                        .navigationTitle("滚动截图").navigationBarTitleDisplayMode(.large).appHelp()
                }.tabItem {Label("滚动截图",systemImage:"viewfinder")}.tag(0)
#endif
                CollageWorkspaceView().tabItem {Label("多图拼接",systemImage:"photo.on.rectangle.angled")}.tag(1)
                WorkdayAlarmHome(isActive: selectedTab == 2).tabItem {Label("调休闹钟",systemImage:"alarm")}.tag(2)
            }
            .task {
#if canImport(ScreenCaptureKit)
                ScrollHostVisibility.shared.set(UIApplication.shared.applicationState == .active)
#endif
                await WorkdayAlarmService.shared.refreshExisting()
            }
            .onChange(of: scenePhase) { _, phase in
#if canImport(ScreenCaptureKit)
                // Inactive also means Control Center over another app. Preserve
                // the last actual scene state until active/background resolves.
                if phase == .active { ScrollHostVisibility.shared.set(true) }
                else if phase == .background { ScrollHostVisibility.shared.set(false) }
#endif
                if phase == .active { Task { await WorkdayAlarmService.shared.refreshExisting() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                Task { await WorkdayAlarmService.shared.refreshExisting() }
            }
        }
    }
}
