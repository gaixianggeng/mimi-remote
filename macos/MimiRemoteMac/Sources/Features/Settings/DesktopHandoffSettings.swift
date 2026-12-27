import SwiftUI

struct DesktopHandoffSettings: View {
    @Binding var isEnabled: Bool
    @State private var confirmsEnable = false

    var body: some View {
        Section("会话接管") {
            Toggle("允许已配对设备退出 ChatGPT", isOn: Binding(
                get: { isEnabled },
                set: { enable in
                    if enable { confirmsEnable = true } else { isEnabled = false }
                }
            ))
            .accessibilityIdentifier("settings.desktopHandoff")
            .confirmationDialog("允许已配对设备退出这台 Mac 上的 ChatGPT？",
                                isPresented: $confirmsEnable, titleVisibility: .visible) {
                Button("允许", role: .destructive) { isEnabled = true }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已配对设备可在手机上确认退出，无需再在 Mac 上批准。这会关闭所有 ChatGPT 窗口，其他任务也可能中断。只建议在自己的设备上开启。")
            }
            Text("手机确认后会请求 ChatGPT 正常退出，再由你选择要继续的会话。遇到保存提示时，需回到 Mac 处理。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}
