import WidgetKit
import SwiftUI
import ActivityKit

@main struct ScrollWidgets: WidgetBundle {
    var body: some Widget {
        ScrollMainControl()
        ScrollNextPageControl()
        ScrollLiveActivity()
    }
}
struct ScrollMainControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind:ScrollControlState.mainKind, provider: ScrollControlProvider()) { phase in
            ControlWidgetButton(action:ToggleScrollIntent()) {
                Label(phase.title,systemImage:"viewfinder")
            }
        }
        .displayName("皮蛋")
        .description("开始滚动截图。在灵动岛点完成后自动保存。")
    }
}
struct ScrollNextPageControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind:ScrollControlState.pageKind, provider: ScrollControlProvider()) { phase in
            ControlWidgetButton(action:NextScrollPageIntent()) {
                Label(phase == .paused ? "继续截图":"接下一页",systemImage:"rectangle.stack.badge.plus")
            }
            .disabled(phase != .recording && phase != .paused)
        }
        .displayName("皮蛋 · 接下一页")
        .description("暂停换页，或继续录制。")
    }
}
struct ScrollControlProvider: ControlValueProvider {
    var previewValue: ScrollControlPhase { .idle }
    func currentValue() async throws -> ScrollControlPhase { ScrollControlState.current }
}
struct ScrollLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for:ScrollActivityAttributes.self) { context in
            VStack(alignment:.leading,spacing:12) {
                Label("皮蛋",systemImage:"viewfinder").font(.headline)
                Text(context.state.message)
                actions(context.state)
            }.padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName:"viewfinder").accessibilityLabel("皮蛋") }
                DynamicIslandExpandedRegion(.trailing) { Text("第 \(context.state.page+1) 页") }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 4) {
                        Text("皮蛋").font(.headline).lineLimit(1)
                        Text(context.state.message).font(.caption.weight(.medium)).lineLimit(2)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) { actions(context.state) }
            } compactLeading: {
                Image(systemName:"viewfinder").accessibilityLabel("皮蛋")
            } compactTrailing: {
                statusIcon(context.state)
            } minimal: { statusIcon(context.state) }
            .keylineTint(.white)
        }
    }
    private func statusIcon(_ state: ScrollActivityAttributes.ContentState) -> some View {
        let symbol: String
        switch state.phase {
        case "choosing", "starting": symbol = "viewfinder"
        case "recording": symbol = "record.circle"
        case "paused": symbol = "pause.circle.fill"
        case "sealing", "processing", "saving": symbol = "hourglass"
        case "saved": symbol = "checkmark.circle.fill"
        default: symbol = "exclamationmark.circle"
        }
        return Image(systemName: symbol).resizable().scaledToFit().frame(width: 18, height: 18)
            .foregroundStyle(state.recording ? Color.red : state.paused ? Color.orange : Color.primary)
            .accessibilityLabel("皮蛋，\(state.message)")
    }
    @ViewBuilder private func actions(_ state:ScrollActivityAttributes.ContentState) -> some View {
        if state.recording || state.paused {
            HStack {
                Button(intent:NextScrollPageIntent()) {
                    Label(state.paused ? "继续":"接下一页",systemImage:state.paused ? "play.fill":"pause.fill")
                        .frame(maxWidth: .infinity).lineLimit(1)
                }.tint(.gray)
                Button(intent:FinishScrollIntent()) {
                    Label("完成",systemImage:"checkmark").frame(maxWidth: .infinity).lineLimit(1)
                }.tint(.red)
            }.buttonStyle(.borderedProminent)
        }
    }
}
