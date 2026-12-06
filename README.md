# LocalFiles

Browse, search and move files between your own devices on the same Wi‑Fi or home network.
Mac, Windows and iPhone first. Android builds from the same Flutter code base.

- **Share this device**: turn sharing on, pick which folders others may see, and set a PIN.
- **Devices**: every device on the network running LocalFiles with sharing on shows up
  automatically (Bonjour/mDNS). You can also add one by IP address or scan the network.
- **Browse a device**: open folders, search by file name, download files or whole folders,
  send files or folders into the folder you're looking at (on desktop you can drag and drop them in),
  and create folders.
- Any number of devices at once, any mix: Mac↔Windows, Mac↔Mac, Windows↔Windows, phone↔computer.
- Downloads go to your **Downloads** folder on Mac and Windows, and to
  **Files › On My iPhone › LocalFiles › Received** on iPhone.

## How it works

Each device that shares runs a small HTTP server on port **47862** (or a free port if that one is
busy) and announces itself as `_localfiles._tcp` over Bonjour. To connect, the other device proves
it knows the PIN with an HMAC challenge, so the PIN itself is never sent over the network. After
5 wrong PINs from one address, that address is locked out for a while. Changing the PIN signs
everyone out. Peers can only reach files inside the folders you share, and symlinks that point
outside them are refused.

**Limits in v0.1**
- Traffic is not encrypted. Anyone on the same network who captures packets could see file contents.
  Use it on networks you trust, like your home Wi‑Fi.
- On iPhone, LocalFiles can only share its own folder (Apple doesn't let apps share the whole
  phone). Add things to it with **Add photos/videos** or **Add files**, or drop files into
  *Files › On My iPhone › LocalFiles*. Keep the app open while other devices use it,
  because iOS pauses apps in the background.
- No delete or rename from a remote device yet, which is deliberate for a first version.

---

## Install and run

Ready-made builds come from GitHub Actions. Open the repo's **Actions** tab, then the latest
**Build** run, and download from **Artifacts** at the bottom. Tagged versions are also listed
under **Releases**.

### macOS

1. Download **LocalFiles-macOS**, unzip it, and drag **LocalFiles.app** into Applications.
2. The app isn't signed with a paid Apple Developer ID, so macOS blocks the first launch. Do one of these:
   - Open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**.
   - Or run this in Terminal: `xattr -dr com.apple.quarantine /Applications/LocalFiles.app`
3. When macOS asks to let LocalFiles **find devices on your local network**, click **Allow**.
   Without that, discovery and connections fail. You can turn it back on in
   *System Settings › Privacy & Security › Local Network*.
4. When another device opens your Desktop, Documents or Downloads folder, macOS asks once for
   permission. To share everything without those prompts, add LocalFiles under
   *Privacy & Security › Full Disk Access*.

### Windows

1. Download **LocalFiles-Windows**, unzip it anywhere (for example `C:\Apps\LocalFiles`), and run `localfiles.exe`.
   Keep the other files in that folder next to it.
2. SmartScreen may say "Windows protected your PC": click **More info › Run anyway**.
3. When Windows Firewall asks, allow access on **Private networks**.
   Your Wi‑Fi has to be set to *Private* (Settings › Network & internet › Wi‑Fi › your network › Private network),
   or other devices can't see or reach the PC.

### iPhone

iOS apps have to be signed before they can run on a phone. A free Apple ID is enough. You'll need a Mac with Xcode.

**Option A: build from Xcode (recommended)**
1. Install Xcode from the App Store and Flutter (see *Building from source* below).
2. `git clone` this repo, then in its folder run `flutter pub get` and `flutter build ios --no-codesign` once, which sets up everything Xcode needs.
3. Open `ios/Runner.xcworkspace` in Xcode. Select **Runner › Signing & Capabilities**:
   - Team: choose your Apple ID (Xcode › Settings › Accounts › add it if needed). It shows up as *Personal Team*.
   - Bundle Identifier: change it to something unique, for example `com.yourname.localfiles`.
4. Plug in the iPhone and trust the computer. Turn on **Settings › Privacy & Security › Developer Mode** on the phone (it restarts).
5. Pick the iPhone as the run target in Xcode and press **Run** (or run `flutter run --release` from the repo folder).
6. On the phone, the first time: **Settings › General › VPN & Device Management** › your Apple ID › **Trust**.
7. When LocalFiles asks to find devices on your local network, tap **Allow**.

With a free Apple ID the app stops opening after 7 days. Run it from Xcode again to renew it.
A paid developer account ($99/year) gives one-year signing and TestFlight.

**Option B: sideload the unsigned IPA.** Download **LocalFiles-iOS-unsigned** and install it with
a tool such as Sideloadly or AltStore. They sign it with your Apple ID.

---

## Using it

1. On each device: open LocalFiles, go to **Share this device**, and turn sharing **on**. Note the PIN, or change it to your own.
   On a computer, choose which folders to share. The default is your home folder.
2. On the device you're working from: open **Devices**. The others appear within a few seconds.
   Click one and enter its PIN (tick *Remember* so you won't be asked again).
3. Browse and search. Click a file to download it, or use **⋮ › Download folder**. Long-press or use **Select** to pick several.
   Use **Send here** (or drag files onto the window on Mac/Windows) to copy files into the folder you're viewing.
4. The **Transfers** tab shows progress, lets you cancel, and opens finished downloads.

**A device doesn't show up?** Check that both are on the same network, sharing is on, and (on Windows)
the network is *Private* and the firewall allowed LocalFiles. Guest Wi‑Fi and some office networks
block devices from seeing each other. Then try **⋮ › Add by IP address** with the address shown
under *Share this device*, or **Scan network**.

---

## Building from source

Requires Flutter (stable, 3.50 or newer): https://docs.flutter.dev/get-started/install

```bash
flutter pub get
flutter test                 # server/client tests
flutter run -d macos         # on a Mac (Xcode installed)
flutter run -d windows       # on Windows (Visual Studio 2022 with "Desktop development with C++")
flutter run -d <iphone-id>   # see the iPhone signing steps above
flutter build macos|windows|ios|apk --release
```

Code map:
- `lib/core/file_server.dart`: the HTTP server (PIN auth, list, search, download, upload, mkdir, path safety)
- `lib/core/peer_client.dart`: the client used to talk to another device
- `lib/core/discovery.dart`: Bonjour announce/browse, manual add, subnet scan
- `lib/core/app_state.dart`: settings, transfers, folder upload/download
- `lib/ui/`: screens

### Protocol (v1)

| Method | Path | Notes |
|---|---|---|
| GET | `/api/info` | `{app, protocol, id, name, platform}` (no auth) |
| GET | `/api/challenge` | `{nonce}` |
| POST | `/api/auth` | `{nonce, proof: hex(HMAC-SHA256(pin, nonce)), clientName}` → `{token}` |
| GET | `/api/roots` | shared folders, `allowUploads` |
| GET | `/api/list?root&path` | directory entries |
| GET | `/api/search?root&path&q` | recursive name search (300 results / 10 s max) |
| GET | `/api/file?root&path` | file download |
| PUT | `/api/upload?root&path&name` | raw body, never overwrites (`name (1).ext`) |
| POST | `/api/mkdir?root&path&name` | |

Authenticated calls send `Authorization: Bearer <token>`.
