import SwiftUI
import UIKit
import UserNotifications

#if canImport(ScreenCaptureKit)
struct ScrollCaptureHome:View {
    @ObservedObject private var capture=ScrollCaptureCoordinator.shared
    @AppStorage("scroll.onboarding.completed") private var introduced=false
    @State private var guide=false
    @State private var deleting: ScrollSession?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:24) {
                    Text("控制中心开始，灵动岛完成。\n皮蛋自动整理并保存到照片。")
                        .foregroundStyle(.secondary)
                    if let message=capture.errorMessage {
                        Label(message,systemImage:"exclamationmark.circle").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if capture.active {
                        VStack(alignment:.leading,spacing:16) {
                            Label(capture.message,systemImage:"record.circle").font(.headline)
                            if capture.session?.phase == .recording || capture.session?.phase == .paused {
                                ViewThatFits(in: .horizontal) {
                                    HStack { captureActions }
                                    VStack(alignment: .leading) { captureActions }
                                }
                            } else {ProgressView()}
                        }.padding(20).frame(maxWidth:.infinity,alignment:.leading).background(.background,in:RoundedRectangle(cornerRadius:24))
                    }
                    VStack(alignment:.leading,spacing:16) {
                        Text("拼接方向").font(.headline)
                        if dynamicTypeSize.isAccessibilitySize {
                            directionPicker.pickerStyle(.menu).controlSize(.large)
                        } else {
                            directionPicker.pickerStyle(.segmented)
                        }
                        Text(capture.axis == .vertical ? "上下滚动，可往返查看。" : "左右滚动，可往返查看。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Toggle("保留状态栏", isOn: $capture.keepsStatusBar).disabled(capture.active)
                        Text("方向与状态栏设置仅用于下一次截图。").font(.caption).foregroundStyle(.secondary)
                        if !capture.active {
                            Button("查看控制中心用法", systemImage: "slider.horizontal.3") { guide=true }
                                .buttonStyle(.borderedProminent).frame(maxWidth: .infinity, minHeight: 44)
                            Text("先打开目标 App，停在内容起点，再从控制中心点「皮蛋」。")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button("从皮蛋打开共享面板", systemImage: "record.circle") { Task { try? await capture.toggle() } }
                                .buttonStyle(.bordered).frame(minHeight: 44)
                            Text("从这里开启共享后，请返回要截取的 App 再滚动。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if capture.session?.phase == .choosing {
                            Button { Task { try? await capture.toggle() } } label: { Text("重新打开共享面板").minimumTapTarget() }
                        }
                    }.padding(20).background(.background,in:RoundedRectangle(cornerRadius:24))
                    if capture.session?.phase == .saved, capture.errorMessage == nil {
                        Label("长图已保存，请在「照片」中查看", systemImage: "checkmark.circle")
                            .font(.subheadline)
                    }
                    if !capture.active, !capture.pendingCaptures.isEmpty {
                        Text("待处理截图").font(.headline)
                        ForEach(capture.pendingCaptures) { work in
                            recoveryRow(work)
                        }
                    }
                    Text("全部在本机处理 · 不录制声音").font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity).padding(.bottom,16)
                }.padding(24)
            }.background(Color(uiColor:.systemGroupedBackground))
                .navigationTitle("滚动截图").navigationBarTitleDisplayMode(.large)
                .appHelp()
                .confirmationDialog("删除这次截图的本地素材？", isPresented: Binding(
                    get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                    titleVisibility: .visible, presenting: deleting) { work in
                    Button("删除素材", role: .destructive) { Task { await capture.discard(work) } }
                    Button("取消", role: .cancel) {}
                } message: { _ in
                    Text("删除后无法恢复，不会影响其他截图或系统「照片」。")
                }
                .sheet(isPresented:$guide, onDismiss: { introduced = true }) {
                    ScrollOnboarding { guide = false }
                }
        }
        .tint(.blue)
        .task {await capture.recover();if !introduced {guide=true}}
        .onChange(of:scenePhase) {_,phase in if phase == .active {Task {await capture.recover()}}}
    }
    private var directionPicker: some View {
        Picker("拼接方向", selection: $capture.axis) {
            Text("纵向").tag(ScrollAxis.vertical)
            Text("横向").tag(ScrollAxis.horizontal)
        }.disabled(capture.active)
    }
    @ViewBuilder private var captureActions: some View {
        Button(capture.session?.phase == .paused ? "继续" : "接下一页") { Task { await capture.nextPage() } }
            .buttonStyle(.bordered).controlSize(.large)
        Button("完成") { Task { await capture.finish() } }
            .buttonStyle(.borderedProminent).controlSize(.large)
    }
    private func recoveryRow(_ pending: ScrollCaptureCoordinator.PendingCapture) -> some View {
        let work = pending.work
        return VStack(alignment: .leading, spacing: 8) {
            Text(work.createdAt, format: .dateTime.month().day().hour().minute())
                .font(.caption).foregroundStyle(.secondary)
            switch work.phase {
            case .permissionRequired:
                CapturePhotoRecovery { Task { await capture.retry(work) } }
            case .saveUncertain:
                Text("保存结果待确认，请先查看「照片」。皮蛋会保留素材，避免重复写入。")
            default:
                Text(work.message ?? "录制被中断，原始素材已保留。")
                if pending.canRetry {
                    Button { Task { await capture.retry(work) } } label: { Text("重试自动处理").minimumTapTarget() }
                }
                if pending.canDiscard {
                    Button(role: .destructive) { deleting = work } label: { Text("删除本次素材").minimumTapTarget() }
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 20))
    }
}
#endif

struct CapturePhotoRecovery: View {
    let retry: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var authorization: PhotoAuthorization?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch authorization {
            case .notDetermined:
                Text("允许添加照片后即可保存，长图已保留。")
                Button(action: retry) { Text("授权并保存").minimumTapTarget() }
            case .authorized:
                Text("可以重新保存，长图已保留。")
                Button(action: retry) { Text("重试保存").minimumTapTarget() }
            case .denied:
                Text("尚未允许添加照片，长图已保留。请在系统设置中开启权限。")
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: { Text("打开系统设置").minimumTapTarget() }
            case .restricted:
                Text("系统限制了添加照片，长图已保留。限制解除后可以回来保存。")
            case nil:
                ProgressView("正在检查照片权限…")
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { authorization = await PhotoKitWriter().authorization() }
        }
    }
}

struct ScrollOnboarding:View {
    let finish:()->Void
    @State private var page=0
    @Environment(\.scenePhase) private var scenePhase
    @State private var photoAuthorization: PhotoAuthorization?
    @State private var notificationAuthorization: UNAuthorizationStatus?
    @State private var requestingPermission = false
    private let titles=["把皮蛋放进控制中心","轻点皮蛋，确认开始","滚动内容，轻点完成"]
    private let details=[
        "以后无论正在看聊天、购物内容还是网页，都能从控制中心开始。",
        "在当前页面确认 Apple 的整个屏幕共享，然后继续滚动。",
        "无需等待固定倒计时。完成后，皮蛋自动整理并保存到照片。"
    ]
    var body:some View {
        NavigationStack {
            VStack(spacing:0) {
                ScrollView {
                    VStack(alignment:.leading,spacing:24) {
                        Text("第 \(page+1) 步，共 \(titles.count) 步").font(.subheadline).foregroundStyle(.secondary)
                        Text(titles[page]).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        Text(details[page]).font(.title3).foregroundStyle(.secondary)
                        illustration.padding(24).frame(maxWidth:.infinity,minHeight:180)
                            .background(.background,in:RoundedRectangle(cornerRadius:28))
                            .accessibilityHidden(true)
                        VStack(alignment:.leading,spacing:22) {
                            if page==0 {
                                GuideStep(number:1,title:"打开控制中心",detail:"从屏幕右上角向下轻扫。使用 iPhone SE 时，从屏幕底部向上轻扫。")
                                GuideStep(number:2,title:"添加控制",detail:"长按空白处或轻点左上角“＋”，再点“添加控制”。")
                                GuideStep(number:3,title:"搜索皮蛋",detail:"添加“皮蛋”，也可以同时添加“皮蛋 · 接下一页”。")
                            } else if page==1 {
                                GuideStep(number:1,title:"停在起点",detail:"先打开要截取的内容，停在想保留的起点。")
                                GuideStep(number:2,title:"轻点控制中心的皮蛋",detail:"控制中心收起后，当前 App 保持不变。")
                                GuideStep(number:3,title:"确认共享整个屏幕",detail:"在 Apple 面板中轻点“共享整个屏幕”（Share Entire Screen）。")
                                GuideStep(number:4,title:"收起系统面板",detail:"共享开始后，轻点面板外的空白处收起提示，再沿设置的方向缓慢滚动；等待时停在原处。")
                            } else {
                                GuideStep(number:1,title:"同一方向轴，可往返滚动",detail:"纵向可上下往返，横向可左右往返。皮蛋按内容顺序去重。")
                                GuideStep(number:2,title:"接下一页",detail:"长按灵动岛，点“接下一页”暂停；切换页面后点“继续”。独立的控制中心控件也能直接暂停或继续。")
                                GuideStep(number:3,title:"到终点，点完成",detail:"点击或展开灵动岛中的皮蛋实时活动，点“完成”。皮蛋会自动整理并保存到系统「照片」。")
                                GuideStep(number:4,title:"自动保存到照片",detail:"完成后打开系统「照片」查看长图。在其他 App 中接收完成提醒需要允许通知。")
                                permissions
                            }
                        }.padding(24).background(.background,in:RoundedRectangle(cornerRadius:28))
                    }.padding(24)
                }
                .id(page)
                Button {
                    if page + 1 < titles.count { page += 1 } else { finish() }
                } label: {
                    Text(page + 1 == titles.count ? "完成引导" : "下一步")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding().background(.bar)
            }.background(Color(uiColor:.systemGroupedBackground)).navigationTitle("皮蛋").navigationBarTitleDisplayMode(.inline)
                .toolbar {ToolbarItem(placement:.topBarTrailing) {Button("关闭",action:finish)}}
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await readPermissions() }
        }
    }

    private func readPermissions() async {
        photoAuthorization = await PhotoKitWriter().authorization()
        notificationAuthorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                if photoAuthorization == .notDetermined {
                    Button("允许添加照片") {
                        requestingPermission = true
                        Task {
                            photoAuthorization = await PhotoKitWriter().requestAddOnly()
                            requestingPermission = false
                        }
                    }.buttonStyle(.bordered).frame(minHeight: 44)
                }
                switch photoAuthorization {
                case .authorized: Text("已允许添加照片。")
                case .denied: Text("尚未允许添加照片，可在系统设置中开启。")
                case .restricted: Text("系统限制了添加照片。")
                case .notDetermined: Text("添加照片权限仅用于保存成品。")
                case nil: EmptyView()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if notificationAuthorization == .notDetermined {
                    Button("允许截图完成提醒") {
                        requestingPermission = true
                        Task {
                            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                            notificationAuthorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                            requestingPermission = false
                        }
                    }.buttonStyle(.bordered).frame(minHeight: 44)
                }
                if let notificationAuthorization {
                    let enabled = [.authorized, .provisional, .ephemeral].contains(notificationAuthorization)
                    Text(enabled ? "已开启截图完成提醒。" : "未开启提醒，仍可正常保存图片。")
                }
            }
        }.font(.footnote).foregroundStyle(.secondary).disabled(requestingPermission)
    }
    @ViewBuilder private var illustration:some View {
        if page==0 {
            VStack(spacing:24) {
                HStack {Image(systemName:"airplane");Spacer();Image(systemName:"wifi");Spacer();Image(systemName:"sun.max.fill")}.font(.title)
                Label("皮蛋",systemImage:"viewfinder").font(.title.bold())
                Label("添加控制",systemImage:"plus").font(.headline)
            }
        } else if page==1 {
            VStack(spacing:20) {
                Label("共享整个屏幕",systemImage:"rectangle.on.rectangle").font(.title3.bold())
                Text("仅在设备上整理画面").foregroundStyle(.secondary)
            }
        } else {
            VStack(spacing:24) {
                Label("完成",systemImage:"checkmark").padding(.horizontal,24).padding(.vertical,12)
                    .foregroundStyle(.white).background(.black,in:Capsule())
                ForEach(0..<3) {_ in Capsule().fill(.secondary.opacity(0.15)).frame(height:12)}
                Image(systemName:"arrow.down").font(.largeTitle)
            }
        }
    }
}
