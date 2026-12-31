<p align="center"><a href="artifacts/designs/mi-loop/README.md"><img src="ios/MimiRemote/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-ios-marketing-1024x1024@1x.png" alt="Mimi Remote’s looping mi logo and design files" width="112" /></a></p>

<h1 align="center">Mimi Remote</h1>

<p align="center"><strong>Away from your desk. Still in the loop.</strong></p>

<p align="center">Remote control for <strong>Codex</strong>, <strong>Claude Code</strong>, <strong>Antigravity</strong>, and <strong>DeepSeek Harness</strong> from your iPhone and iPad.<br/>Your Mac, Windows, or Linux computer keeps running the agent — you follow live progress, reply, approve commands, and review diffs.<br/>Free and open-source apps · Optional Mimi Relay · No Mimi account.</p>

<p align="center"><a href="README.zh-CN.md">简体中文</a> · <a href="https://remote.code89757.com/">Website</a> · <a href="https://remote.code89757.com/start/">Setup guide</a> · <a href="https://remote.code89757.com/updates/">What’s new</a> · <a href="https://apps.apple.com/us/app/mimi-remote/id6778076511">App Store</a> · <a href="https://testflight.apple.com/join/jhGPbSk6">TestFlight</a> · <a href="https://github.com/gaixianggeng/mimi-remote/releases/latest">Desktop downloads</a></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/progress-en-dark.webp" />
    <img src="web/assets/demo/progress-en-light.webp" alt="Live turn progress on iPhone, showing current steps and tool output" width="30%" />
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/ipad-en-dark.webp" />
    <img src="web/assets/demo/ipad-en-light.webp" alt="Multi-column iPad workspace with projects, active sessions, and live conversation" width="64%" />
  </picture>
</p>

Your agents, projects, and session history all stay on your own computer. Mimi Remote connects over a trusted local network, Tailscale, self-hosted Tailcat, or optional Mimi Relay, turning live conversations, tool steps, subagent progress, approvals, and diffs into a native iPhone and iPad interface. Mimi Remote is an independent project, unaffiliated with OpenAI, Anthropic, Google, DeepSeek, or Tailscale.

## What you can do

- **Watch it work:** follow live replies, tool steps, turn checklists, and subagent progress. Continue a session you started on your computer without re-explaining the project.
- **Step in anytime:** answer the agent's questions, approve or reject commands, queue the next prompt, or interrupt a running turn. Questions and approvals stay inside the conversation, and notifications alert you once when a turn finishes.
- **Review and finish:** with Codex, inspect code diffs and run Worktree and Git actions right from your phone or iPad.
- **One app, four agents:** switch between **Codex**, **Claude Code**, **Antigravity (`agy`)**, and **DeepSeek Harness**. See [Runtimes](#runtimes) for each runtime's capabilities.
- **One phone, several computers:** pair multiple Mac, Windows, or Linux computers with separate credentials and switch active hosts in **Devices**. Sessions stay on the computer that owns them.
- **Built for both screens:** a compact layout on iPhone, a multi-column workspace on iPad.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/ask-en-dark.webp" />
    <img src="web/assets/demo/ask-en-light.webp" alt="Answering an agent question directly inside the iPhone conversation" width="31%" />
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/approve-en-dark.webp" />
    <img src="web/assets/demo/approve-en-light.webp" alt="Approving or rejecting a command in Ask for Approval mode on iPhone" width="31%" />
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/review-en-dark.webp" />
    <img src="web/assets/demo/review-en-light.webp" alt="Reviewing code diffs and test results on iPhone" width="31%" />
  </picture>
</p>

<p align="center"><sub>Screenshots use sample data and adapt automatically to GitHub’s light and dark themes. The app supports English and Simplified Chinese.</sub></p>

## Runtimes

| Runtime | On mobile | Setup |
| --- | --- | --- |
| **Codex** | Main runtime: sessions, live progress, subagents, approvals, task controls, diff review, and Worktree/Git tools. | Install and sign in to [Codex CLI](https://learn.chatgpt.com/docs/codex/cli) (or ChatGPT desktop on Mac). |
| **Claude Code** (experimental) | Sessions, live task checklists, foreground/background subagents, and approvals. No goals, archive, or fork. | Install and sign in to [Claude Code](https://code.claude.com/docs/en/quickstart). Mimi Remote Mac and the Windows installer bundle the Claude adapter (Mac enables it automatically once signed in; other hosts enable it manually). Linux and Homebrew hosts install the legacy bridge separately ([Skill steps](packaging/skill/install-mimi-remote/SKILL.md)). |
| **Antigravity** (experimental) | New sessions, live plans, subagent/swarm progress, and approvals. | Sign in to the Antigravity CLI (`agy`). On Linux, [install the optional adapter and enable the channel](bridges/agy-acp/README.md#linux). |
| **Pi Coding Agent** (experimental) | Continue the same conversation on mobile and in the terminal, stream replies, and interrupt turns. Text only; sending requires Turbo. | On macOS or Linux, [install the adapter and Pi extension](bridges/pi/README.md) separately and opt in. |
| **DeepSeek Harness** | Text sessions, live checklists, team tasks, and read-only authorized member inspection. No attachments, Skills, goals, or archive. | Run Harness on the host, then connect it from Mimi Remote Mac. Harness manages its own execution permissions. |

In chats that support attachments, use Files to add UTF-8 text (including extensionless files), PDF, DOCX, XLSX, PPTX, ODT, ODS, ODP, ZIP, and common images up to 20 MiB each. Your paired computer caches the original. The agent receives up to 128 KiB of text or an image preview. PDFs can include up to four page images. Animated images use the first frame. ZIP previews list file names and sizes only. Update both the app and the computer host to use the new formats.

Technical details: [Claude adapter](bridges/claude-sdk/README.md) · [legacy Claude bridge](docs/claude-bridge-architecture.md) · [Antigravity adapter](bridges/agy-acp/README.md) · [DeepSeek Harness protocol](docs/deepseek-harness-protocol.md).

## Get started

Requirements: an iPhone or iPad on **iOS / iPadOS 18+**, and a computer that stays awake while you connect — **macOS 15+**, **Windows 10 22H2 or Windows 11 (x64)**, or **Linux** (x86_64 or ARM64 with a systemd user session). See the interactive [Setup guide](https://remote.code89757.com/start/) or follow the steps below:

1. **Sign in to an agent on your computer** — for example [Codex CLI](https://learn.chatgpt.com/docs/codex/cli) (on Mac, ChatGPT desktop also works), Claude Code, or Antigravity CLI (`agy`).
2. **Install the desktop host** from [Releases](https://github.com/gaixianggeng/mimi-remote/releases/latest):
   - **Mac:** open `Mimi-Remote-Mac.dmg`, drag **Mimi Remote Mac** to Applications, and launch it. The unified main window walks you through selecting your code folder, checking runtimes, and pairing.
   - **Windows:** run the `Mimi-Remote-Setup` installer and open Mimi Remote from the notification area.
   - **Linux:** unpack the `linux` release archive and run the included installer (the Linux tray and management terminal support both English and Chinese).
   Checksums, upgrades, and rollback steps are documented in the [installation guide](docs/install-upgrade-rollback.md).
3. **Install the mobile app** from the [App Store](https://apps.apple.com/us/app/mimi-remote/id6778076511), join [TestFlight](https://testflight.apple.com/join/jhGPbSk6), or [build from source](ios/MimiRemote/README.md). On your home screen it appears as **mimi**.
4. **Pair by QR code** — scan the QR code shown in the desktop window (or menu bar / tray pairing action). If you cannot scan, copy the pairing link and paste it in the app, or run `agentd pair --qr-only` in a terminal to display the QR code without printing the long-lived token.
5. **Open a workspace** — after connecting, tap any project in your code folder to continue an active session or start a new one.

To add another computer, repeat these steps on it. To let Codex install, upgrade, or diagnose the host for you, use the [install-mimi-remote Skill](packaging/skill/install-mimi-remote).

## How it differs from remote desktop and SSH

| | Remote desktop | SSH + tmux | Mimi Remote |
| --- | --- | --- | --- |
| What you see on the phone | Your whole desktop, zoomed in to read | Terminal text | Conversation, tool steps, approvals, and diffs laid out for mobile |
| How you reply and approve | Click and type on a tiny screen | Type and press keys in a terminal | A native composer and buttons |
| When a turn ends | No alert | Needs extra setup | A single lock-screen notification |
| First connection | Install remote-control software and sign in | Enable SSH, set up keys, install tmux | Install Mimi Remote on the computer, scan a QR code |

Mimi Remote controls agent sessions only. To operate the whole computer or an arbitrary shell from your phone, a remote desktop or SSH client is a better fit.

## How it works

```mermaid
flowchart LR
    Mobile["Mimi Remote<br/>iPhone / iPad"] <-->|"LAN, Tailscale, Tailcat<br/>or Mimi Relay"| Host["Your computer<br/>agentd gateway"]
    Host <--> Codex["Codex App Server"]
    Host <--> Claude["Claude Code adapter<br/>optional"]
    Host <--> Agy["Antigravity adapter<br/>optional"]
    Host <--> DeepSeek["DeepSeek Harness<br/>optional"]
```

`agentd` on your computer authenticates the app and routes requests to the selected runtime. There is no Mimi account and no cloud session hosting. Keep `agentd` on a private network; do not expose its plain HTTP port to the public Internet.

New sessions use **Full File Access** by default, so agents run commands and edit files without asking each time. To confirm actions one by one, change **Default permissions** to **Ask for Approval** in app settings. See [SECURITY.md](SECURITY.md) for the security model and risks.

Mimi Remote is a session client, not a remote shell, and does not run agents on iOS. Sessions created in Codex Desktop's ordinary "This Mac" mode are not shared; connect Desktop through the [shared App Server](docs/shared-ssh-app-server.md) to continue them on mobile.

<details>
<summary><strong>Network, proxy, Tailcat, and push notification details</strong></summary>

- **Windows loopback & system proxy:** On Windows, the Codex App Server listens on a loopback WebSocket (`127.0.0.1`) and is not exposed directly to the LAN. If the PC reaches the Internet through an unauthenticated Windows system proxy (such as a local proxy app), Codex and Claude started by Mimi Remote use it automatically, including when the proxy app is toggled on or off. Upstream proxies that require a 407 authentication challenge (including NTLM or Negotiate) are not supported by this relay; configure a directly usable proxy in `codex.env` or `claude.env` instead.
- **Self-hosted Tailcat & optional Mimi Relay:** Mac, Windows, and Linux hosts offer an optional self-hosted Tailcat connection (off by default) that reaches the host without installing the Tailscale app — on Windows it also works without LAN access and adds no firewall rule (enable the built-in connection in the Windows app before pairing). Every Tailcat connection contacts a DERP relay for discovery and initial handshake, then switches end-to-end encrypted traffic to a direct path when possible; otherwise the relay continues forwarding encrypted packets. Relays still process connection metadata even after switching to a direct path. Self-hosted Tailcat defaults to Tailscale-operated relays (or your own self-hosted relay); optional Mimi Relay uses Mimi-operated subscription/authorization and relay servers and cannot read your prompts or code.
- **End-of-turn notifications:** You can enable notifications when viewing a running session. Notifications go through a small push service that receives only the APNs device token, random identifiers and anonymous short tags for the computer and session, the runtime and event type (`completed`, `failed`, or `stopped`), and an expiry — never prompts, code, or session content. See the [privacy policy](docs/privacy-policy.md).

</details>

## FAQ

**Do I sign in to OpenAI, Anthropic, or Google on my phone?**\
No. The app only connects to the computer you paired. Agents use the CLI sign-in already on your computer, and Mimi Remote never handles those credentials.

**Does my computer need to stay on?**\
Yes. Agents run locally on your computer, so it needs to stay awake and online while you connect.

**Where are my sessions stored?**\
On your computer, managed directly by Codex, Claude Code, Antigravity, or DeepSeek Harness. Mimi Remote has no cloud account and does not host sessions.

**How do I connect when I'm not on the same Wi-Fi?**\
Use Tailscale, self-hosted Tailcat, or optional Mimi Relay — see [How it works](#how-it-works).

**Does it cost anything?**\
The iOS/iPadOS app and desktop hosts are free and open source, and LAN, Tailscale, and self-hosted Tailcat connections remain free. Optional **Mimi Relay** lets you reach your computer across networks without another networking tool. It is offered only in the mainland China App Store at **¥18/month** or **¥128/year** (both plans include a 7-day free trial once per Apple ID within the subscription group; Apple confirms the final price before purchase). Each subscription supports up to 3 computers and 5 phones or tablets. Entitlements restore with the same Apple ID, while host addresses and credentials stay local so a new device pairs again. Free LAN, Tailscale, and self-hosted Tailcat connections remain available in all storefronts. See [subscription terms](docs/terms-of-use.md). Model usage counts against the accounts signed in on your computer.

**How is this different from official mobile remote features?**\
Official tools each serve their own agent. Mimi Remote puts Codex, Claude Code, Antigravity, and DeepSeek Harness in one native app, supports Mac, Windows, and Linux hosts with multi-computer switching, adds a multi-column iPad workspace, and is fully open source.

## Contributing

This repository contains the SwiftUI iPhone/iPad app, Go `agentd` host, native Mac app (main window & menu bar), Windows WinUI app and tray, Linux tray (English & Chinese), and the Claude SDK, legacy Claude, and Antigravity ACP adapters. Start with [CONTRIBUTING.md](CONTRIBUTING.md) for checks and conventions, and the [iOS build guide](ios/MimiRemote/README.md) for building the mobile app. Maintainers run `bash ./scripts/verify-release.sh` before a formal release.

Report bugs and ideas in [GitHub Issues](https://github.com/gaixianggeng/mimi-remote/issues/new). Report vulnerabilities privately through [SECURITY.md](SECURITY.md). For help, see the [support page](docs/support.md).

## License

Mimi Remote's own code and documentation use [GPLv3 with an additional store-distribution permission](LICENSE). The [Claude bridge](bridges/claude/LICENSE) is GPLv3-only. Third-party notices are in [NOTICE.md](NOTICE.md) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The license does not cover the Mimi Remote name or icons; see the [trademark policy](TRADEMARKS.md) and [terms of use](docs/terms-of-use.md).
