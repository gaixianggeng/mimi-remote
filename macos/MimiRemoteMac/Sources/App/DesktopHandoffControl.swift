import AppKit
import Darwin
import Security

/// Short-lived helper launched only by the signed, bundled agentd. It never
/// connects to the desktop app's internal services or reads its session data.
@MainActor
enum DesktopHandoffControl {
    static let flag = "--codex-desktop-control"
    static let preference = "allowPairedDesktopQuit"
    private static let appID = "com.gaixianggeng.mimi.mac"

    struct Target {
        let identity: String
        let requestQuit: () -> Bool
        let waitForExit: () -> Bool
    }

    enum Lookup {
        case absent, invalid
        case verified(Target)
    }

    static func run() -> Int32 {
        guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == flag,
              authorizedParent(), let command = readLine(), command.utf8.count <= 160 else { return EX_NOPERM }
        let response = execute(command, enabled: localPermission, lookup: lookup)
        print(response)
        return EX_OK
    }

    static func execute(_ command: String, enabled: () -> Bool, lookup: () -> Lookup) -> String {
        guard enabled() else { return "disabled" }
        let action = command.split(separator: " ", omittingEmptySubsequences: false)
        guard command == "prepare" || (action.count == 2 && action[0] == "quit" && !action[1].isEmpty)
        else { return "unavailable" }
        switch lookup() {
        case .absent: return "not_running"
        case .invalid: return "unavailable"
        case .verified(let target):
            if command == "prepare" { return "ready \(target.identity)" }
            guard action[1] == target.identity else { return "changed" }
            guard enabled() else { return "disabled" }
            guard target.requestQuit() else { return "refused" }
            // AppKit accepting the request does not mean the user accepted a
            // save dialog. Never force quit or infer success from the timeout.
            guard target.waitForExit() else { return "waiting" }
            guard case .absent = lookup() else { return "changed" }
            return "exited"
        }
    }

    private static func localPermission() -> Bool {
        UserDefaults.standard.persistentDomain(forName: appID)?[preference] as? Bool == true
    }

    private static func authorizedParent() -> Bool {
        let parent = getppid()
        let bundle = Bundle.main.bundleURL
        let binary = bundle.appending(path: AgentdSupervisorCommand.agentdRelativePath)
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = UInt32(path.count)
        guard parent > 1, getuid() != 0, getuid() == geteuid(),
              ServiceManagementClient.installationLocationError(bundleURL: bundle) == nil,
              proc_pidpath(parent, &path, count) > 0,
              URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath() == binary.resolvingSymlinksInPath(),
              let identity = ServiceManagementClient.codeSigningIdentity(at: bundle),
              identity.identifier == appID, let team = identity.teamIdentifier, !team.isEmpty,
              AgentdSupervisor.validateRunningAgentd(pid: parent, teamIdentifier: team)
        else { return false }
        return getppid() == parent
    }

    private static func lookup() -> Lookup {
        var console = stat()
        guard stat("/dev/console", &console) == 0, console.st_uid == getuid() else { return .invalid }
        let apps = NSRunningApplication.runningApplications(
            withBundleIdentifier: SessionOpenTarget.codexDesktopBundleID
        ).filter { !$0.isTerminated }
        if apps.isEmpty { return .absent }
        guard apps.count == 1, let app = apps.first, app.isFinishedLaunching,
              app.bundleURL?.standardizedFileURL.path == "/Applications/ChatGPT.app",
              let info = processInfo(app.processIdentifier), info.pbi_uid == getuid(),
              !isAncestor(app.processIdentifier), signatureMatches(app.processIdentifier)
        else { return .invalid }
        let identity = "\(app.processIdentifier)-\(info.pbi_start_tvsec)-\(info.pbi_start_tvusec)"
        return .verified(Target(
            identity: identity,
            requestQuit: { !app.isTerminated && app.terminate() },
            waitForExit: {
                let deadline = ContinuousClock.now + .seconds(8)
                while !app.isTerminated && ContinuousClock.now < deadline {
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                }
                return app.isTerminated
            }
        ))
    }

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func isAncestor(_ candidate: pid_t) -> Bool {
        var pid = getppid()
        for _ in 0..<128 {
            if pid <= 1 { return false }
            guard pid != candidate, let info = processInfo(pid) else { return true }
            pid = pid_t(info.pbi_ppid)
        }
        return true
    }

    private static func signatureMatches(_ pid: pid_t) -> Bool {
        let requirement = #"identifier "com.openai.codex" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        var code: SecCode?
        var expected: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess,
              let expected, SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], expected) == errSecSuccess
    }
}
