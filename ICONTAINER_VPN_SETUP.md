# iContainer – Local VPN integration (experimental)

## What's been changed

- Preserved the original LiveContainer runtime and existing SideStore integration.
- Added a distinct Packet Tunnel extension target: `iContainerTunnel`.
- Added `iContainerTunnel/PacketTunnelProvider.swift` implementing local IPv4
  loopback routing modeled after LocalDevVPN's default `10.7.0.0` / `10.7.0.1`.
- Added `iContainerVPNView.swift` to the `LiveContainerSwiftUI` target and
  linked it from the existing Settings screen.
- Added a **separate** `entitlements.vpn.xml` opt-in profile for the main app;
  kept `entitlements.xml` unchanged for baseline builds.
- The extension target is *unsigned by default* (`CODE_SIGNING_ALLOWED=NO`) to
  avoid pretending the provided IPA is installable without signing support.

## Essential preparation

1. Register/authorize the app ID and tunnel extension ID with Network
   Extensions > packet-tunnel-provider capability in your Apple Developer team.
2. Host bundle ID uses `LIVECONTAINER_BUNDLE_IDENTIFIER` (see
   `xcconfigs/Global.xcconfig`); extension ID must be exactly the host bundle ID
   with `.TunnelProv` appended. Do not change only one side.
3. Change the **main app target's** `CODE_SIGN_ENTITLEMENTS` from
   `entitlements.xml` to `entitlements.vpn.xml` only when the appropriate profile
   is available. The *extension* uses its own `iContainerTunnel.entitlements`.
4. Enable signing on extension target (`CODE_SIGNING_ALLOWED=YES`) for device
   builds, and use an explicit provisioning profile for the extension. Ensure
   the app and extension are both signed and the entitlements are in both
   provisioning profiles. A GitHub Actions unsigned archive is not an
   installable, authorized VPN app.
5. To avoid losing data, do NOT delete your existing installation to test
   another bundle ID. Back up apps and container data first.

## Build from Windows via GitHub Actions

- Restore the 3 original git submodules (`fishhook`, `litehook`, `OpenSSL`)
  using `git submodule update --init --recursive` in an actual git clone.
  This sanitized ZIP does not include `.git` metadata or submodule contents.
- Use the existing `.github/workflows/build.yml` workflow (Xcode 27.2 runner).
- The workflow downloads SideStore at packaging time, so its output cannot
  be fully reproduced offline or without build-time dependencies.
- Run `xcodebuild -list -project LiveContainer.xcodeproj` in CI to verify the
  `iContainerTunnel` target; inspect `LiveContainer.app/PlugIns/iContainerTunnel.appex`
  in the resulting archive/IPA.
- For a real device, use a proper signing/export step for **both** the host and
  the extension. Do not assume generic SideStore re-signing retains the Network
  Extension capability or embedded extension.

## Manual tests on iPhone iOS 26

1. Run original LiveContainer+SideStore as baseline.
2. Install signed iContainer with the tunnel extension preserved.
3. In Settings > iContainer Local VPN, press Connect. Accept iOS VPN permission.
4. Check the connection status. In SideStore check the exact IPs being used.
5. Test Refresh All via the existing integrated SideStore UI.
6. Disconnect via iContainer; check you can reconnect and refresh again.
7. Check behavior on Wi-Fi, mobile data, airplane mode, reboot, and app exit.

## Limitations

- Not tested on an iPhone or Xcode here; compile/sign/runtime still require CI
  and actual device verification.
- A VPN status of `connected` does not prove minimuxer can reach device services.
- Auto-start / auto-stop around SideStore Refresh has not yet been connected.
- The IP routes may require adapting for your SideStore version.
- No automatic promise of background Refresh or no-VPN signing.
- `NetworkExtension` capability is mandatory, and free Apple IDs generally
  cannot provide arbitrary Packet Tunnel signing capabilities.
