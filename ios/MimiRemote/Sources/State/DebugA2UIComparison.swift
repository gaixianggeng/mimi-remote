#if DEBUG
import SwiftUI

/// Local-only gallery. Every tab passes through the conversation, file reader
/// and normal renderer. No network, special clock view or simulated button state.
struct DebugA2UIComparison: View {
    enum Example: String, CaseIterable {
        case native, html, progress, form

        var title: String {
            switch self {
            case .native: L10n.text("ui.a2ui_native_tab")
            case .html: "HTML"
            case .progress: L10n.text("ui.a2ui_progress_tab")
            case .form: L10n.text("ui.a2ui_simple_tab")
            }
        }
    }

    enum Provider: String, CaseIterable {
        case codex = "Codex"
        case claude = "Claude"
        case agy
    }

    let appStore: AppStore
    @State private var example = Example.native
    @State private var provider = Provider.codex

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker(L10n.text("ui.a2ui_samples"), selection: $example) {
                    ForEach(Example.allCases, id: \.self) {
                        Text(verbatim: $0.title).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("demo.samples")
                Menu {
                    Picker(selection: $provider) {
                        ForEach(Provider.allCases, id: \.self) {
                            Text(verbatim: $0.rawValue).tag($0)
                        }
                    } label: { Text(verbatim: provider.rawValue) }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: provider.rawValue)
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .font(.footnote.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                }
                .fixedSize()
                .accessibilityIdentifier("demo.provider")
            }
            .frame(maxWidth: 640)
            .padding(.horizontal, 14).padding(.vertical, 2)
            DebugAgyHTMLPreviewFixture(appStore: appStore, example: example, source: provider)
                .id(example.rawValue + provider.rawValue)
        }
    }
}
#endif
