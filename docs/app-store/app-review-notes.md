# App Review Notes — Mimi Remote

Mimi Remote is a native developer-tool client for a computer owned by, or explicitly authorized for use by, the user.

This submission includes the optional Mimi Relay auto-renewable subscription. The app and computer software remain free and open source. Local-network, Tailscale, and self-hosted Tailcat connections remain free.

The iOS app does not execute downloaded code, provide arbitrary shell access, provide AI models or model subscriptions, or host project data. Code execution occurs only on the configured host. Managed connection uses developer-operated subscription and device authorization services and, when direct connectivity is unavailable, a relay for end-to-end encrypted traffic. The developer cannot read prompts, source code, conversations, or file contents. The control service processes Apple-signed purchase evidence, device identifiers and public keys, dedicated managed authorization credentials, and coarse connection results. It does not receive host access tokens or private keys. Message notifications use a separate developer-operated push service that receives APNs routing data, anonymous tags, and fixed event types. See the Privacy Policy for retention and deletion details.

Self-hosted Tailcat is a separate optional connection, off by default. It first contacts a DERP relay for discovery and the initial handshake, then uses direct connectivity when available; its default public relay is operated by Tailscale. Managed connection uses Tailcat with WireGuard end-to-end encryption and Mimi-operated DERP relays. Relays process IP addresses, public keys, connection times, and traffic volume. Official relays accept only registered and authorized nodes under a valid subscription. The manual endpoint review steps below do not require a subscription.

The GitHub link on the Connection screen points to this project's public Release page and a free, signed and notarized macOS companion app. The iOS app only opens or shares the URL. It does not download, install, or execute the macOS binary on iOS. Subscription purchases use Apple in-app purchase. App Review can use the manual Endpoint below without installing the macOS companion app; testing managed connection itself requires a computer running Mimi.

## Resolution of the previous China mainland issue

- Public App Store metadata uses neutral feature descriptions. Current screenshots show recognizable Runtime names and icons only where they appear in the real App UI, so users can identify the compatible host-side CLI they selected.
- Mimi Remote is an independent third-party client and does not claim affiliation with or endorsement by OpenAI, Anthropic, or other Runtime providers.
- The iOS app has no ChatGPT/OpenAI sign-in, API-key field, model subscription, or hosted model endpoint. Its in-app purchase pays only for Mimi Relay, not model access or usage credits.
- On iOS 26 and later, voice input defaults to live on-device transcription. Existing saved selections are preserved. Users may select Codex transcription, which sends a recording directly to their configured host and uses their own host-side Codex session; older iOS versions use this mode. The Mimi Remote developer never receives recordings in either mode.
- Compatible command-line developer runtimes are installed, configured, and authenticated by the user on the host computer. Mimi Remote does not provide or resell access to those tools.

## Review credentials

A reviewer can use a Mac running the free companion app and a disposable sample repository. If the developer supplies a separate review computer, put its access and availability dates only in App Store Connect → App Review Information. These public template fields must be replaced privately before use:

- Endpoint: `<REVIEW_HTTPS_ENDPOINT>`
- Access token: `<REVIEW_ACCESS_TOKEN>`
- Availability: `<START_DATE_UTC>` through `<END_DATE_UTC>`

Do not publish a real access token or private endpoint in this repository.

Please use manual connection because normal QR tickets expire after 10 minutes and are not suitable for a long-lived review environment. A QR ticket can be reused only during that window.

## Review steps

1. Launch Mimi Remote.
2. Choose manual connection on the Connection screen.
3. Enter the Endpoint and Access token from App Review Information, then connect.
4. Open the `Mimi Review Sample` workspace.
5. Open the prepared session, or create a new coding session.
6. Send a prompt such as `Summarize this sample project without changing files.`
7. Open the Changes or Inspector area to review the sample Git status and diff.
8. Optional: new sessions default to Full File Access, which does not ask for approval. To see the approval UI, choose Ask for Approval in the composer's permission menu or in Me → Default permissions, then request a small README edit and accept or decline it.
9. Open Me → About & Legal to view the Privacy Policy and Terms of Use, and Me → Diagnosis and Support for the Support page.
10. Open Me → Language & Voice to switch between English and Simplified Chinese without restarting the app.

## Subscription and managed connection review

1. Use Apple’s Sandbox purchase environment. Before pairing, open Mimi Relay in the connection guide. On a paired device, go to Devices → Connection Method → Relay Service → Mimi Relay. Opening the subscription page leaves the current connection unchanged.
2. Tap “Do I need a relay?” to compare a local network with cellular data. The public relay costs nothing. Users can also follow the self-hosting guide and pay their own infrastructure costs.
3. Select the monthly or annual plan. Verify that only the selected plan, price and renewal disclosure change. The separate purchase button opens Apple’s confirmation sheet. The mainland China App Store plans are ¥18 monthly (`com.gaixianggeng.mimi.managed.monthly`) and ¥128 annually (`com.gaixianggeng.mimi.managed.annual`). Eligible subscribers can try one plan free for seven days within the group. StoreKit supplies the localized offer. There is no lifetime plan or Family Sharing.
4. Complete a Sandbox purchase. If Apple approval is pending or the service cannot verify a confirmed purchase, use Check Status or Sync Again. After verification, check the validity date under View Subscription. Sandbox renewal and trial periods are accelerated.
5. Tap Restore Purchases using the original Apple Account. On a new phone or tablet, restore the subscription and pair each computer separately. Addresses, private keys and access credentials stay on the original device.
6. To test the managed connection, use the Mimi companion app on a computer with a sample workspace. Keep it awake and online. Choose the built-in connection, display a fresh pairing QR code and scan it in Mimi. On a cellular-capable device, enable the relay, turn off Wi-Fi manually and run Test over Cellular. A direct path is expected when available.
7. In Linked Devices, verify the limits of three computers and five phones or tablets. Confirm removal of a test device to release its slot. Device removal preserves registration history and sample files. Only previously linked devices can use legacy beta access.
8. Open Manage Apple Subscription to change the billing cycle or cancel renewal. Removing a device or uninstalling the app leaves renewal unchanged. Expiry or revocation ends managed access. Free connection methods remain available.

### Review access outside the mainland China storefront

If this storefront does not offer Mimi Relay, review Restore Purchases, the free connections and the self-hosting guide. The manual HTTPS review steps above work without a subscription. Use the mainland China Sandbox for the purchase, trial, device registration, expiry and refund checks.

Provide any demonstration video and review computer details privately through App Store Connect. Verify those details and attach both subscription review screenshots before submission.

## Network and security model

- The review Endpoint uses HTTPS. Mimi Remote also supports private local/Tailscale HTTP addresses, but blocks public cleartext HTTP in the app.
- The access token is stored in the iOS Keychain.
- The host gateway restricts projects to configured roots and exposes an allowlisted protocol surface. It does not expose a general-purpose remote shell.
- The developer does not receive readable project content, prompts, host access tokens, or private keys. Managed connection collects subscription and device authorization records and coarse connection diagnostics. The relay only forwards end-to-end encrypted content. The Privacy Policy and App Privacy answers describe these services alongside push notifications.

## Permissions

- Camera: scanning a pairing QR code, or taking a photo the user explicitly chooses to attach to a message. Captured photos are not saved to the photo library.
- Microphone and speech recognition: optional user-initiated dictation.
- Local network: connecting to a user-configured host.

Manual endpoint entry and keyboard input remain available if camera, microphone, or speech permissions are declined.

Review contact:

- Name: `<REVIEW_CONTACT_NAME>`
- Email: `gaixg94@gmail.com`
- Phone: `<REVIEW_CONTACT_PHONE>`
