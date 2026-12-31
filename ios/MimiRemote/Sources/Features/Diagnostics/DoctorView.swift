import Foundation
import SwiftUI
import UIKit

struct DoctorDiagnosticReport: Decodable, Equatable {
    let ok: Bool
    let version: String
    let listen: String
    let checks: [DoctorDiagnosticCheck]
}

struct DoctorDiagnosticCheck: Decodable, Equatable, Identifiable {
    let name: String
    let ok: Bool
    let level: String?
    let message: String
    let fix: String?

    var id: String { name }

    var displayName: String {
        switch name {
        case "token": return L10n.text("ui.access_token")
        case "projects": return L10n.text("ui.project_configuration")
        case "codex": return "Codex CLI"
        case "runtime": return "Agent Runtime"
        case "tailscale": return "Tailscale"
        case "config-file": return L10n.text("ui.profile_permissions")
        case "app-server-token-file": return L10n.text("ui.app_server_credentials_file")
        case "codex-app-server": return "Codex app-server"
        case "claude-bridge": return "Claude bridge"
        case "app-server": return "app-server gateway"
        case "app-server-upstream": return "app-server upstream"
        case "agentd-port": return L10n.text("ui.agentd_port")
        case "app-server-port": return L10n.text("ui.app_server_port")
        default: return name
        }
    }

    /// The Mac service currently returns Chinese prose. Render stable check states locally so
    /// the Doctor screen follows the app language; the raw response remains available below.
    var displayMessage: String {
        let failedKey: String
        let passedKey: String
        switch name {
        case "token":
            passedKey = "ui.doctor_access_token_ready"
            failedKey = "ui.doctor_access_token_needs_attention"
        case "projects":
            passedKey = "ui.doctor_projects_ready"
            failedKey = "ui.doctor_projects_needs_attention"
        case "codex":
            passedKey = "ui.doctor_codex_cli_ready"
            failedKey = "ui.doctor_codex_cli_needs_attention"
        case "runtime":
            passedKey = "ui.doctor_runtime_ready"
            failedKey = "ui.doctor_runtime_needs_attention"
        case "tailscale":
            passedKey = "ui.doctor_tailscale_ready"
            failedKey = "ui.doctor_tailscale_needs_attention"
        case "config-file", "app-server-token-file":
            passedKey = "ui.doctor_sensitive_file_ready"
            failedKey = "ui.doctor_sensitive_file_needs_attention"
        case "codex-app-server":
            passedKey = "ui.doctor_codex_app_server_ready"
            failedKey = "ui.doctor_codex_app_server_needs_attention"
        case "claude-bridge":
            passedKey = "ui.doctor_claude_bridge_ready"
            failedKey = "ui.doctor_claude_bridge_needs_attention"
        case "app-server", "app-server-upstream":
            passedKey = "ui.doctor_gateway_ready"
            failedKey = "ui.doctor_gateway_needs_attention"
        case "agentd-port", "app-server-port":
            passedKey = "ui.doctor_port_ready"
            failedKey = "ui.doctor_port_needs_attention"
        default:
            return L10n.text(ok ? "ui.doctor_check_passed" : (isWarning ? "ui.doctor_check_warning" : "ui.doctor_check_failed"))
        }
        return L10n.text(ok ? passedKey : failedKey)
    }

    var displayFix: String? {
        guard !ok else { return nil }
        switch name {
        case "token": return L10n.text("ui.doctor_fix_token")
        case "projects": return L10n.text("ui.doctor_fix_projects")
        case "codex": return L10n.text("ui.doctor_fix_codex")
        case "runtime": return L10n.text("ui.doctor_fix_runtime")
        case "tailscale": return L10n.text("ui.doctor_fix_tailscale")
        case "config-file", "app-server-token-file": return L10n.text("ui.doctor_fix_sensitive_file")
        case "codex-app-server": return L10n.text("ui.doctor_fix_codex_app_server")
        case "claude-bridge": return L10n.text("ui.doctor_fix_claude_bridge")
        case "app-server", "app-server-upstream": return L10n.text("ui.doctor_fix_gateway")
        case "agentd-port", "app-server-port": return L10n.text("ui.doctor_fix_port")
        default: return L10n.text("ui.doctor_fix_generic")
        }
    }

    var hasRawDiagnosticDetails: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !(fix?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var isWarning: Bool {
        !ok && level == "warning"
    }
}

struct DoctorDiagnosticDocument: Equatable {
    let report: DoctorDiagnosticReport
    let rawJSON: String
}

enum DoctorDiagnosticError: LocalizedError, Equatable {
    case invalidEndpoint
    case invalidHTTPResponse
    case httpStatus(code: Int, message: String?)
    case invalidPayload(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return L10n.text("ui.the_mac_assistant_address_is_invalid_please_return")
        case .invalidHTTPResponse:
            return L10n.text("ui.mac_assistant_returned_an_unrecognized_network_response")
        case .httpStatus(let code, let message):
            let detail = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if detail.isEmpty {
                return L10n.format("ui.diagnostic_request_failed_http_value_please_check_mac", code)
            }
            return L10n.format("ui.diagnostic_request_failed_http_value_value", code, detail)
        case .invalidPayload(let detail):
            return L10n.format("ui.the_diagnostic_result_format_cannot_be_recognized_value", detail)
        }
    }
}

enum DoctorDiagnosticsParser {
    static func doctorURL(endpoint: String) throws -> URL {
        guard var components = URLComponents(string: AgentAPIClient.normalizedEndpoint(endpoint)),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              components.host != nil else {
            throw DoctorDiagnosticError.invalidEndpoint
        }
        components.path = "/api/doctor"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw DoctorDiagnosticError.invalidEndpoint
        }
        return url
    }

    static func parseDoctorResponse(data: Data, response: URLResponse) throws -> DoctorDiagnosticDocument {
        try validate(data: data, response: response)
        do {
            let report = try JSONDecoder().decode(DoctorDiagnosticReport.self, from: data)
            return DoctorDiagnosticDocument(
                report: report,
                rawJSON: formatDiagnosticPayload(data, fallback: L10n.text("ui.diagnosis_result_is_not_utf_8"))
            )
        } catch {
            throw DoctorDiagnosticError.invalidPayload(error.localizedDescription)
        }
    }

    static func parseRawResponse(data: Data, response: URLResponse, fallback: String) throws -> String {
        try validate(data: data, response: response)
        return formatDiagnosticPayload(data, fallback: fallback)
    }

    static func validate(data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw DoctorDiagnosticError.invalidHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DoctorDiagnosticError.httpStatus(
                code: http.statusCode,
                message: serverErrorMessage(from: data)
            )
        }
    }

    static func formatDiagnosticPayload(_ data: Data, fallback: String) -> String {
        // 诊断接口默认返回紧凑 JSON；本地排序和缩进便于复制给排障人员。
        if let object = try? JSONSerialization.jsonObject(with: data),
           let prettyData = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
           ),
           let prettyText = String(data: prettyData, encoding: .utf8) {
            return prettyText
        }
        return String(data: data, encoding: .utf8) ?? fallback
    }

    private static func serverErrorMessage(from data: Data) -> String? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["message", "error"] {
                if let value = object[key] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
                if let nested = object[key] as? [String: Any],
                   let value = nested["message"] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : String(text.prefix(500))
    }
}

private enum DoctorOperation {
    case doctor
    case history
}

private enum DoctorLoadState: Equatable {
    case idle
    case loading
    case loaded(DoctorDiagnosticDocument)
    case failed(String)
}

private enum HistoryDiagnosticLoadState: Equatable {
    case idle
    case loading
    case loaded(String)
    case failed(String)
}

struct DoctorView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var doctorState: DoctorLoadState = .idle
    @State private var historyState: HistoryDiagnosticLoadState = .idle
    @State private var activeOperation: DoctorOperation?
    @State private var isRawJSONExpanded = false
    @State private var isHistoryJSONExpanded = false

    let showsHistoryDiagnostics: Bool

    init(showsHistoryDiagnostics: Bool = false) {
        self.showsHistoryDiagnostics = showsHistoryDiagnostics
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                statusRow(tokens: tokens)
                if doctorState != .loading {
                    Button {
                        Task { await runDoctor() }
                    } label: {
                        SettingsValueLabel(
                            title: L10n.text("ui.recheck"),
                            systemImage: "arrow.clockwise",
                            titleTint: tokens.accent,
                            iconTint: tokens.accent
                        )
                    }
                    .settingsStandardListRow()
                    .disabled(activeOperation != nil)
                    .accessibilityHint(L10n.text("ui.request_doctor_diagnosis_results_from_mac_assistant"))
                    .accessibilityIdentifier("settings.doctor.recheck")
                }
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                if case .failed = doctorState {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.text("ui.check_the_mac_assistant_codex_cli_app_server"))
                        historyAvailability
                    }
                    .settingsSectionFooterStyle()
                }
            }
            .settingsGroupRowStyle()

            if case .loaded(let document) = doctorState {
                reportSections(document, tokens: tokens)
            }

            if showsHistoryDiagnostics {
                historySection(tokens: tokens)
            }
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.computer_diagnostics"))
        .navigationBarTitleDisplayMode(.inline)
        .tint(tokens.accent)
        .task {
            guard doctorState == .idle else { return }
            await runDoctor()
        }
    }

    @ViewBuilder
    private func statusRow(tokens: ThemeTokens) -> some View {
        switch doctorState {
        case .idle:
            SettingsValueLabel(
                title: L10n.text("ui.diagnostics_have_not_been_run_yet"),
                value: L10n.text("ui.click_recheck_to_get_status_from_mac_assistant"),
                systemImage: "stethoscope",
                valueBelowTitle: true
            )
            .settingsStandardListRow()
        case .loading:
            loadingRow(L10n.text("ui.running_doctor"))
        case .failed(let message):
            SettingsValueLabel(
                title: L10n.text("ui.diagnostic_request_failed"),
                value: message,
                systemImage: "exclamationmark.triangle.fill",
                valueBelowTitle: true,
                iconTint: tokens.warning
            )
            .textSelection(.enabled)
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.doctor.failure")
        case .loaded(let document):
            let report = document.report
            let status = report.summaryStatus
            SettingsValueLabel(
                title: status.summaryTitle,
                value: report.summaryDetail,
                systemImage: status.symbol,
                valueBelowTitle: true,
                iconTint: status.tint(tokens)
            )
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.doctor.summary")
        }
    }

    private func loadingRow(_ title: String) -> some View {
        HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
            ProgressView().frame(width: SettingsLayoutMetrics.iconSlot)
            Text(title).settingsTitleFont()
        }
        .padding(.vertical, 10)
        .settingsRow()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func reportSections(_ document: DoctorDiagnosticDocument, tokens: ThemeTokens) -> some View {
        let report = document.report
        ForEach(report.groups) { group in
            Section {
                ForEach(group.checks) { check in
                    DoctorCheckRow(check: check, status: group.status, tokens: tokens)
                        .settingsStandardListRow()
                }
            } header: {
                SettingsGroupHeader(title: group.status.title)
            }
            .settingsGroupRowStyle()
        }

        Section {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent(L10n.text("ui.service_version"), value: report.version.isEmpty ? L10n.text("ui.unknown") : report.version)
                    LabeledContent(L10n.text("ui.listening_address"), value: report.listen.isEmpty ? L10n.text("ui.not_configured") : report.listen)
                    Text(L10n.text("ui.check_the_mac_assistant_codex_cli_app_server"))
                        .settingsCaptionStyle()
                }
                .settingsDetailFont()
                .textSelection(.enabled)
                .padding(.bottom, 14)
            } label: {
                SettingsValueLabel(title: L10n.text("ui.doctor_service_info"), systemImage: "server.rack")
            }
            .disclosureGroupStyle(SettingsDisclosureGroupStyle())
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.doctor.service")

            rawJSONRow(
                title: L10n.text("ui.doctor_raw_json"),
                text: document.rawJSON,
                isExpanded: $isRawJSONExpanded,
                tokens: tokens
            )
        } header: {
            SettingsGroupHeader()
        } footer: {
            historyAvailability.settingsSectionFooterStyle()
        }
        .settingsGroupRowStyle()
    }

    @ViewBuilder
    private var historyAvailability: some View {
        if !showsHistoryDiagnostics {
            Text(L10n.text("ui.historical_diagnostics_are_only_displayed_after_developer_mode"))
        }
    }

    private func historySection(tokens: ThemeTokens) -> some View {
        Section {
            if historyState == .loading {
                loadingRow(L10n.text("ui.loading_historical_diagnostics"))
            } else {
                Button {
                    Task { await runHistoryDiagnostics() }
                } label: {
                    SettingsValueLabel(
                        title: L10n.text("ui.load_historical_diagnostics"),
                        systemImage: "clock.arrow.circlepath",
                        titleTint: tokens.accent,
                        iconTint: tokens.accent
                    )
                }
                .settingsStandardListRow()
                .disabled(activeOperation != nil)
                .accessibilityIdentifier("settings.doctor.history")
            }
            if case .failed(let message) = historyState {
                SettingsValueLabel(
                    title: L10n.text("ui.failed_to_load_historical_diagnostics"),
                    value: message,
                    systemImage: "exclamationmark.triangle",
                    valueBelowTitle: true,
                    iconTint: tokens.warning
                )
                .textSelection(.enabled)
                .settingsStandardListRow()
            }
            if case .loaded(let text) = historyState {
                rawJSONRow(
                    title: L10n.text("ui.historical_diagnostic_json"),
                    text: text,
                    isExpanded: $isHistoryJSONExpanded,
                    tokens: tokens
                )
            }
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                SettingsGroupHeader(title: L10n.text("ui.historical_diagnosis"))
                Text(L10n.text("ui.historical_diagnostics_may_display_the_local_machine_path"))
                    .settingsCaptionStyle()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, SettingsLayoutMetrics.groupTitleBottomSpacing)
            }
            .listRowInsets(EdgeInsets(
                top: 0, leading: SettingsLayoutMetrics.rowHorizontalInset,
                bottom: 0, trailing: SettingsLayoutMetrics.rowHorizontalInset
            ))
        }
        .settingsGroupRowStyle()
    }

    private func rawJSONRow(
        title: String,
        text: String,
        isExpanded: Binding<Bool>,
        tokens: ThemeTokens
    ) -> some View {
        DisclosureGroup(isExpanded: isExpanded) {
            Button {
                UIPasteboard.general.string = text
            } label: {
                SettingsValueLabel(
                    title: L10n.text("ui.copy_original_json"),
                    systemImage: "doc.on.doc",
                    titleTint: tokens.accent,
                    iconTint: tokens.accent
                )
            }
            .buttonStyle(.plain)
            .accessibilityHint(L10n.text("ui.copy_complete_diagnostic_content_to_clipboard"))
            ScrollView(.horizontal) {
                Text(text)
                    .font(.footnote.monospaced())
                    .foregroundStyle(tokens.primaryText)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .background(tokens.codeBlock, in: RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 12)
        } label: {
            SettingsValueLabel(title: title, systemImage: "chevron.left.forwardslash.chevron.right")
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        .settingsStandardListRow()
    }

    @MainActor
    private func runDoctor() async {
        guard activeOperation == nil else {
            return
        }
        activeOperation = .doctor
        isRawJSONExpanded = false
        doctorState = .loading
        defer { activeOperation = nil }

        do {
            let url = try DoctorDiagnosticsParser.doctorURL(endpoint: appStore.connectionEndpoint)
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("Bearer \(appStore.token)", forHTTPHeaderField: "Authorization")
            MimiProtocolContract.applyClientHeaders(to: &request)
            let (data, response) = try await diagnosticResponse(for: request)
            try Task.checkCancellation()
            doctorState = .loaded(try DoctorDiagnosticsParser.parseDoctorResponse(data: data, response: response))
        } catch is CancellationError {
            doctorState = .idle
        } catch {
            doctorState = .failed(displayMessage(for: error))
        }
    }

    @MainActor
    private func runHistoryDiagnostics() async {
        guard activeOperation == nil else {
            return
        }
        activeOperation = .history
        historyState = .loading
        defer { activeOperation = nil }

        do {
            guard var components = URLComponents(string: AgentAPIClient.normalizedEndpoint(appStore.connectionEndpoint)) else {
                throw DoctorDiagnosticError.invalidEndpoint
            }
            components.path = "/api/debug/codex-history"
            var queryItems = [URLQueryItem(name: "limit", value: "120")]
            if let projectID = sessionStore.selectedProjectID {
                queryItems.append(URLQueryItem(name: "project_id", value: projectID))
            }
            components.queryItems = queryItems
            guard let url = components.url else {
                throw DoctorDiagnosticError.invalidEndpoint
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("Bearer \(appStore.token)", forHTTPHeaderField: "Authorization")
            MimiProtocolContract.applyClientHeaders(to: &request)
            let (data, response) = try await diagnosticResponse(for: request)
            try Task.checkCancellation()
            historyState = .loaded(try DoctorDiagnosticsParser.parseRawResponse(
                data: data,
                response: response,
                fallback: L10n.text("ui.historical_diagnostic_results_are_not_utf_8")
            ))
            isHistoryJSONExpanded = true
        } catch is CancellationError {
            historyState = .idle
        } catch {
            historyState = .failed(displayMessage(for: error))
        }
    }

    private func diagnosticResponse(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if DEBUG
        // 截图模式只使用演示档案，诊断页也不应把请求发到演示地址。
        if appStore.debugLaunchConfiguration.seedsStoreScreenshotUI, let url = request.url {
            if ProcessInfo.processInfo.arguments.contains("--debug-doctor-unreachable") {
                throw URLError(.cannotConnectToHost)
            }
            let sample = """
            {"ok":true,"version":"1.0","listen":"localhost","checks":[
                {"name":"token","ok":true,"message":"Configured"},
                {"name":"projects","ok":true,"message":"Ready"},
                {"name":"codex","ok":true,"message":"Ready"},
                {"name":"tailscale","ok":false,"level":"warning","message":"Offline","fix":"Sign in"}
            ]}
            """
            let data = Data((url.path == "/api/doctor" ? sample : "[]").utf8)
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw DoctorDiagnosticError.invalidHTTPResponse
            }
            return (data, response)
        }
        #endif
        return try await URLSession.shared.data(for: request)
    }

    private func displayMessage(for error: Error) -> String {
        guard let urlError = error as? URLError else {
            return error.localizedDescription
        }

        switch urlError.code {
        case .notConnectedToInternet:
            return L10n.text("ui.the_device_currently_has_no_network_connection_restore")
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost:
            return L10n.text("ui.unable_to_connect_to_mac_assistant_please_confirm")
        case .timedOut:
            return L10n.text("ui.timeout_connecting_to_mac_assistant_please_confirm_that")
        case .userAuthenticationRequired, .userCancelledAuthentication:
            return L10n.text("ui.access_code_verification_failed_please_pair_again_in")
        default:
            // 未知 URL 错误保留稳定的中文说明和错误码，便于支持人员定位且不泄露底层英文文案。
            return L10n.format("ui.the_network_request_failed_error_code_value_please", urlError.errorCode)
        }
    }
}

enum DoctorCheckStatus: CaseIterable {
    // 显示顺序与服务端检查顺序无关，组内仍保留原顺序。
    case failed, warning, passed

    var title: String {
        switch self {
        case .failed: L10n.text("ui.doctor_failed_checks")
        case .warning: L10n.text("ui.reminder")
        case .passed: L10n.text("ui.passed")
        }
    }

    var summaryTitle: String {
        switch self {
        case .failed: L10n.text("ui.discover_issues_that_need_to_be_addressed")
        case .warning: L10n.text("ui.service_available_reminders_available")
        case .passed: L10n.text("ui.service_available")
        }
    }

    var symbol: String {
        switch self {
        case .failed: "xmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .passed: "checkmark.circle.fill"
        }
    }

    func tint(_ tokens: ThemeTokens) -> Color {
        switch self {
        case .failed: .red
        case .warning: tokens.warning
        case .passed: tokens.success
        }
    }
}

extension DoctorDiagnosticReport {
    struct CheckGroup: Identifiable {
        let status: DoctorCheckStatus
        let checks: [DoctorDiagnosticCheck]
        var id: DoctorCheckStatus { status }
    }

    var groups: [CheckGroup] {
        let grouped = Dictionary(grouping: checks) { check -> DoctorCheckStatus in
            if check.ok { return .passed }
            return check.isWarning ? .warning : .failed
        }
        return DoctorCheckStatus.allCases.compactMap { status in
            grouped[status].map { CheckGroup(status: status, checks: $0) }
        }
    }

    var summaryStatus: DoctorCheckStatus {
        guard ok else { return .failed }
        return checks.contains(where: \.isWarning) ? .warning : .passed
    }

    var summaryDetail: String {
        switch summaryStatus {
        case .failed: L10n.text("ui.check_out_the_suggestions_for_handling_failed_items")
        case .warning:
            L10n.format(
                "ui.required_checks_passed_optional_suggestions",
                L10n.plural("ui.optional_suggestions_count", count: checks.filter(\.isWarning).count)
            )
        case .passed: L10n.text("ui.all_necessary_checks_by_doctor_passed")
        }
    }
}

private struct DoctorCheckRow: View {
    let check: DoctorDiagnosticCheck
    let status: DoctorCheckStatus
    let tokens: ThemeTokens

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text(check.displayMessage)
                if check.displayName.caseInsensitiveCompare(check.name) != .orderedSame {
                    Text(check.name).font(.footnote.monospaced())
                }
                if check.hasRawDiagnosticDetails {
                    Text(L10n.text("ui.mac_returned_raw_diagnostic_details"))
                        .settingsCaptionStyle()
                    if !check.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(check.message)
                    }
                    if let fix = check.fix?.trimmingCharacters(in: .whitespacesAndNewlines), !fix.isEmpty {
                        Text(L10n.text("ui.doctor_raw_fix")).settingsCaptionStyle()
                        Text(fix)
                    }
                }
            }
            .settingsDetailFont()
            .foregroundStyle(tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.bottom, 14)
            .padding(.leading, SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing)
        } label: {
            SettingsValueLabel(
                title: check.displayName,
                value: check.displayFix,
                systemImage: status.symbol,
                valueBelowTitle: true,
                iconTint: status.tint(tokens)
            )
            .accessibilityLabel([check.displayName, status.title, check.displayFix].compactMap { $0 }.joined(separator: ", "))
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
    }
}
