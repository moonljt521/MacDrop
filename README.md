# MoonDrop

**English** | [简体中文](README.zh-CN.md)

Native file transfer between **Mac, iPhone and Android** over the local network. No cloud, no accounts, no third-party servers — bytes move directly between devices.

| Platform | Stack | Directory | Minimum OS | Version |
|---|---|---|---|---|
| macOS | Swift · AppKit | [`macos/`](macos) | macOS 13 | 1.6.2 |
| iOS | Swift · SwiftUI · Network.framework | [`ios/`](ios) | iOS 16 | 1.6.2 |
| Android | Kotlin · platform APIs | [`android/`](android) | Android 10 (API 29) | 1.6.2 |

> The product is MoonDrop; the repository and the LAN protocol keep their original `macdrop` identifiers (`_macdrop._tcp`, `com.macdrop.*`) so existing installs stay compatible.

## Features

- Bonjour discovery, self-healing (resolve retries, re-advertising, watchdog)
- Subnet scan and manual peer entry for networks that block multicast
- Apple devices on a *different* Wi-Fi in range show up too, tagged "peer-to-peer" (AWDL); Android devices need the same Wi-Fi
- Custom device name on every platform (menu bar → Rename this Mac; iOS: 本机 → 重命名本机; Android: 本机 → 重命名本机)
- Send files, or pick photos and videos straight from the library (iOS / Android: Send from Photos; macOS: menu → Send from Photos…)
- On macOS, copy text with ⌘C and press the global shortcut ⌃⌥V (or the menu bar → Send Clipboard Text): it is written to `剪贴板-timestamp.txt` and sent as a regular txt file. Right-click the panel → Paste and Send works too; apps that allow it can still drag selected text/links onto the panel (no receiver changes needed)
- Receive on any platform, with progress on both ends
- Open or share files from other apps (iOS: Open in / Share, Android: share sheet)
- Entering the app turns clipboard text into a pending `.txt` file, ready to send (iOS / Android; switchable off in settings)
- The connection details show the current Wi-Fi name, so a missing peer is explained at a glance (iOS / Android; reading the name needs location authorization)
- Tap a received file to preview it with the system viewer; folders are browsable in-app on iOS
- Received photos and videos are saved exactly once — no duplicate gallery entries (iOS and Android; Android's toggle chooses whether media goes straight into the MoonDrop album directory)
- "Sent" and "Received" keep a log, each with a one-tap clear (clearing received deletes ordinary files; media already in the system photo library is kept)
- Verified delivery: the byte count is checked before a file is handed over
- Trust a device once and its next sends are accepted automatically, no tap needed (all three platforms; revoke any time from the receiver's settings or menu bar)
- Outside the foreground the phone switches to notifications: accept or decline right on the notification, and a completion notification opens straight to the transfer history (iOS / Android)

## How it works

```
Sender                                  Receiver
┌────────────┐  POST /macdrop/begin   ┌────────────┐
│ 2 MiB      │ ────────────────────► │ staging    │
│ chunks +   │  POST /macdrop/chunk   │ size check │
│ offsets    │ ────────────────────► │ finalize   │
└────────────┘  POST /macdrop/finish  └────────────┘
```

- **Discovery** — Bonjour `_macdrop._tcp`, with resolve retries, re-advertising after a wake/foreground and a watchdog that restarts a silent browser. Instance names must be unique, so a name clash (two devices called "MacBook Pro") retries as "MacBook Pro (2)" instead of silently staying invisible. A peer leaves the list only when it really goes away.
- **Fallback** — if the network drops multicast, *Scan the LAN* probes port `52345` across the local /24 and adds whatever answers; manual entry by IP also works.
- **Transfer** — HTTP/1.1 with keep-alive; 2 MiB chunks travel over up to 3 parallel connections, each acknowledged before the next one starts.
- **Integrity** — the receiver compares the written byte count with the announced size and rejects mismatches.
- **Trust** — senders include their device ID (`fromid`) in `/macdrop/begin`. A receiver that remembers a trusted ID answers 200 straight away and skips the confirmation prompt; senders that don't send `fromid` fall back to matching the device name.
- **Delivery** — macOS and iOS move a verified file into place; Android publishes a pending `MediaStore` entry. MediaStore collections are MIME-based views of one table, so Android writes images/videos straight into `Pictures/MoonDrop` or `Movies/MoonDrop` instead of saving a second copy (a JPG in `Download/` is still indexed by gallery apps).

### Endpoints

| Method | Path | Purpose |
|---|---|---|
| GET | `/macdrop/ping` | Health check: device name, port and device type (`mac` / `phone` / `pad`) |
| POST | `/macdrop/begin?id=&name=&path=&size=&root=&from=&fromid=` | Announce a transfer, create the staging file (`fromid` is the sender's device ID, used to recognise trusted devices) |
| POST | `/macdrop/chunk?id=&offset=` | Append a chunk (raw body) |
| POST | `/macdrop/finish?id=` | Verify and deliver |
| POST | `/macdrop/abort?id=` | Discard an incomplete transfer |

Default port is `52345`. When it is taken, an app falls back to a random port and advertises the real one through Bonjour.

## Build and run

### macOS

```bash
cd macos && ./build-app.sh      # dist/MoonDrop.app and dist/MoonDrop.zip
```

On the target Mac: unzip, then run `install.command`. It quits the running copy, installs to `/Applications/MoonDrop.app`, clears the quarantine attribute and launches.

### iOS

Requires Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
cd ios
xcodegen generate
open MoonDropMobile.xcodeproj      # pick a team, then run on a device
```

Command-line release build (and install on a device):

```bash
cd ios
xcodegen generate
xcodebuild -project MoonDropMobile.xcodeproj -target MoonDropMobile \
    -sdk iphoneos26.2 -configuration Release build
# product: ios/build/Release-iphoneos/MoonDrop.app
xcrun devicectl device install app --device <device-id> \
    ios/build/Release-iphoneos/MoonDrop.app
```

> Use `-target ... -sdk ...` rather than `-scheme ... -destination ...`: the latter has to
> resolve a device destination and fails with "iOS 26.2 is not installed" on machines
> without an iOS simulator runtime. The code also uses a SwiftUI API that only exists in
> iOS 26 (`sharedBackgroundVisibility`), so it must be compiled with an Xcode 26+ SDK —
> Xcode 16.2 fails with "no member 'sharedBackgroundVisibility'".

The Local Network permission is requested on first launch. Received files are in **Files → On My iPhone → MoonDrop → Received**.

### Android

Requires JDK 17+ and the API 36 SDK.

```bash
cd android && ./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Both `debug` and `release` are signed with the project release key, so a debug build can replace an installed release build and vice versa. The key lives in a git-ignored `android/keystore.properties`:

```properties
storeFile=keystore/moondrop-release.jks
storePassword=…
keyAlias=moondrop
keyPassword=…
```

Keep `keystore/moondrop-release.jks` and that password backed up — losing them means future builds can no longer update an installed app. Without the file the build fails on purpose.

Ordinary files are published to **Download/来自另一台Mac**. With the default setting, photos and videos go straight to **Pictures/MoonDrop** / **Movies/MoonDrop** as the single copy — they are not saved a second time. The receiver runs as a `connectedDevice` foreground service (not subject to Android 15+'s 6-hour `dataSync` background limit), holds its own multicast lock, re-registers Bonjour on network/IP changes, and runs brief system-alarm self-checks (about once a minute, system-scheduled during deep sleep) to rebuild a dead listener (without holding a long-term wake lock).

> Note: a persistent notification, Bonjour resolution, and a successful TCP handshake are all handled by the OS/kernel and can keep working even while the ROM has frozen the app process (cgroup freezer). If background transfers fail to arrive, turn off battery optimization via the in-app "Background Receiving & Keep-alive" panel. On Xiaomi/Redmi also set Battery Saver to **No restrictions**, allow auto-start, and lock the app in Recents. The macOS sender retries connection-level failures for up to 90 seconds (cancelable) to allow the phone time to wake, while failing fast on explicit rejections (HTTP 403).

## Usage

1. Start MoonDrop on both devices, on the same network.
2. Send: pick files, pick photos/videos from the library (or drag files or selected text onto the macOS panel). iOS and Android ask which device to use.
3. The receiver announces the finished file — tap it to preview, or use **Share** to pass it on. Photos and videos are already in the system library; MoonDrop puts them there directly rather than copying a second time.

History: "Sent" and "Received" each keep a list with a one-tap clear in the section header. Clearing received deletes ordinary downloaded files, but photos and videos already in the system photo library are kept on both Android and iOS — on Android they only disappear from the received list (the app remembers the clear timestamp and filters older gallery entries).

Name the devices you can see: **Rename this Mac** in the macOS menu, and 重命名本机 in the 本机 card on iOS / Android.

When devices are online on the same Wi-Fi but do not appear: check the address and advertise line in the 本机 card, then use **Scan the LAN**; if that fails too, add the peer by IP. Peers tagged "peer-to-peer" are on a different Wi-Fi and reachable over the AirDrop-style direct link — Apple devices only.

To send from another app, use **Share → MoonDrop** (Android) or **Open in / Share → MoonDrop** (iOS). Files are staged and are only sent once you pick a target.

## Data locations

| Content | Path |
|---|---|
| Settings | `UserDefaults` (`com.macdrop.settings.v1`) |
| Device name | same settings store (macOS), `com.macdrop.mobile.deviceName` (iOS), `macdrop/device_name` (Android) — falls back to the host or model name |
| Staging | `~/Library/Application Support/MoonDrop/.staging` (macOS), app sandbox (mobile) |
| Transfer log | `~/Library/Application Support/MoonDrop/logs/transfer.log` |
| Received files | `~/Downloads/来自另一台Mac` (macOS), `Download/来自另一台Mac` (Android, non-media), `Files → On My iPhone → MoonDrop → Received` (iOS) |
| Received media | `Pictures/MoonDrop` and `Movies/MoonDrop` (Android, default — this is the received file itself, not a copy), the photo library (iOS) |

## Testing

```bash
cd macos
./test-e2e.sh 52399      # chunked transfer, SHA256, name collision, staging cleanup
./test-discovery.sh      # two instances: discovery, no self-discovery, same-name peers
./test-multi-file.sh     # many files: a selection larger than the receiver's session limit still arrives
./test-text-send.sh      # dragged text: written to 剪贴板-timestamp.txt and sent over the file channel, content matches
```

## Security

- Plain HTTP: traffic is **not** encrypted, and the receiver does **not** authenticate senders.
- A host that can reach the port may request a transfer, but the receiver must explicitly accept each batch before any staging file is created. Rejected requests never reach the received files or photo library.
- Peer file names are sanitized, chunk offsets and sizes are bounded, and existing files are never overwritten.
- `/macdrop/quit` is loopback-only and exists on macOS only.

## Limitations

- Transfers are not resumable; an interrupted transfer is discarded.
- iOS suspends discovery and listening in backgrounded apps, so keep the receiver in the foreground for large files. Android uses a `connectedDevice` foreground service + multicast lock + periodic alarm self-check; OEM battery-freeze policies still require disabling battery optimization (set to "No restrictions" on Xiaomi).
- The subnet scan only finds devices listening on the default port `52345`, and nothing works across a network that isolates clients from each other.
- Reaching a device on a *different* Wi-Fi works only between Apple devices (AWDL peer-to-peer); Android needs the same Wi-Fi.
- Only the byte count is verified, not a content hash.
- Android lists received files flat, without their folder hierarchy.

## Layout

```
macos/    Swift package + AppKit menu bar app
ios/      SwiftUI app (XcodeGen) with a Share extension
android/  Kotlin app (Gradle)
assets/   icon sources
tools/    icon generator
```

## Development notes

- Swift 6 renamed several `NetService` APIs; older snippets no longer compile.
- Validate `sockaddr` lengths: IPv4 is 16 bytes, not `sockaddr_storage.size`.
- Bonjour also finds the local advertisement; filter it out by the resolved address plus the listening port, never by display name.
- A duplicate service instance name makes the second publisher fail (`didNotPublish`, code -72001) and that device stays invisible forever — retry with a ` (2)` suffix. `macos/test-discovery.sh` 验证 5 covers it.
- iOS tears the published Bonjour record down when the app is suspended; re-advertise when it returns to the foreground.
- macOS signs with a stable Apple Development identity: an ad-hoc signature resets the Local Network permission on every reinstall, so peers are listed but every send fails with `NSURLError -1009`.
- Distribute the zip rather than the `.app` directory, so AppleDouble files do not break the signature.
- Android gallery duplicates: `MediaStore` collections are MIME-based views of a single table, so a JPG written under `Download/` is already indexed by gallery apps. Never "save a second copy into `Pictures/`" — write media straight into its final album directory once, and have the received list query all destination directories.
- Clearing received must not delete gallery assets: Android deletes only the `Downloads` entries and records a clear timestamp (seconds); the `Images`/`Video` queries add `DATE_ADDED > clearedAt` (timestamp is shifted back 1s so a file arriving in the same second is not hidden forever). Older photos stay in the library while the list looks empty.
- On Android, never trust `OpenableColumns.SIZE` for `content://` files from the gallery or cloud providers (stale media-library cache, cloud originals ending early): the receiver validates every chunk against the size declared in `begin` (last chunk = size - offset), and a few bytes off gets a 400 “分块大小不符” (chunk size mismatch). `resolveFile` now prefers `openFileDescriptor().statSize`, and before sending a content:// file the sender spools it into cache and takes the actual byte count as its size (videos over 128 MB are exempt); a short read is retried once, then reported as “not fully read” instead of letting the peer answer 400.
- The receiver caps how many files it accepts at once (8). A sender that opens every file's session up front gets the 9th rejected (429) and the whole transfer fails — so sessions are now opened in waves: open a wave, transfer it (`finish` frees the receiver's slots), then open the next. `macos/test-multi-file.sh` covers this.
- On macOS, never block inside a `URLSession` callback waiting for another request: completion handlers run on a **serial** queue, so a `semaphore.wait()` for the next request's callback deadlocks (it looks like "every session was created but not a single chunk went out"). An empty file's final `finish` has to run on a worker thread, never on the callback thread.
- The iOS icon is not in an `AppIcon.appiconset` but shipped as loose PNGs declared through `CFBundleIconFiles`: actool has to thin an icon set with device idioms for the simulator platform as well, which requires a simulator runtime to be installed (without one it fails with "No available simulator runtimes for platform iphonesimulator"). The asset catalog keeps only the 1024 marketing icon and the device-sized PNGs ship as ordinary resources. **Switch back to an asset-catalog icon on a machine that has a simulator runtime installed.**
