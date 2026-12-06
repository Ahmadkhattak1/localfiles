# LocalFiles

Browse, search and move files between your own devices on the same Wi‑Fi or home network.
Native apps for **Mac** and **iPhone** (Swift/SwiftUI), **Windows** (C#/WPF) and **Android** (Kotlin/Jetpack Compose).
They all speak the same small protocol ([docs/PROTOCOL.md](docs/PROTOCOL.md)), so any device works with any other:
Mac↔Windows, Mac↔Mac, Windows↔Windows, phone↔computer, and as many devices at once as you like.

- **Share this device**: turn sharing on, pick which folders others may see, and set a PIN.
- **Devices**: other devices with sharing on show up automatically (Bonjour/mDNS).
  You can also add one by IP address or scan the network.
- **Browse a device**: open folders, search by file name, download files or whole folders,
  send files or folders into the folder you're looking at (drag and drop works on Mac and Windows),
  and create folders.
- Downloads go to your **Downloads** folder on Mac and Windows, and to
  **Files › On My iPhone › LocalFiles › Received** on iPhone.

## Download

Go to **[Releases](../../releases)** and download the file for your device:

| Device | File |
|---|---|
| Mac (Apple Silicon and Intel, macOS 13+) | `LocalFiles-x.y.z-macOS.dmg` |
| Windows 10/11 (64-bit) | `LocalFiles-Setup-x.y.z.exe` (installer) or `LocalFiles-Windows-portable.zip` |
| iPhone / iPad (iOS 16+) | `LocalFiles-x.y.z-iOS-unsigned.ipa` (needs signing, see below) |
| Android 10+ | `LocalFiles-x.y.z-Android.apk` |

### Mac

1. Open the `.dmg` and drag **LocalFiles** into **Applications**.
2. The app isn't notarized with a paid Apple Developer ID, so macOS blocks the first launch. Do one of these:
   - Open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**.
   - Or run in Terminal: `xattr -dr com.apple.quarantine /Applications/LocalFiles.app`
3. When macOS asks to let LocalFiles **find devices on your local network**, click **Allow**.
   (You can change it later in *System Settings › Privacy & Security › Local Network*.)
4. The first time another device opens your Desktop, Documents or Downloads, macOS asks once.
   To share everything without those prompts, add LocalFiles under *Privacy & Security › Full Disk Access*.

### Windows

1. Run `LocalFiles-Setup-x.y.z.exe`. It installs for your user only, so no admin rights are needed.
   (Or unzip the portable zip and run `LocalFiles.exe`.) Closing the window keeps LocalFiles running in the
   system tray so sharing continues; right-click the tray icon to quit. If something goes wrong, details are in
   `%LOCALAPPDATA%\LocalFiles\localfiles.log`.
2. SmartScreen may say "Windows protected your PC" because the app isn't code-signed: click **More info › Run anyway**.
3. When Windows Firewall asks, allow LocalFiles on **Private networks**. Your Wi‑Fi must be set to *Private*
   (Settings › Network & internet › Wi‑Fi › your network › *Private network*), or other devices can't see or reach the PC.

### Android

1. Download `LocalFiles-x.y.z-Android.apk` on the phone and open it. Android asks to allow installs from your
   browser or Files app the first time: allow it, then tap **Install**.
2. To share the phone's storage, open **This phone**, tap **Allow**, and turn on *Allow access to manage all files*
   for LocalFiles. Without it you can still browse other devices, download and send files.
3. Allow notifications: while sharing or transferring, LocalFiles shows a notification so Android keeps it running.
4. To send files from any app, use **Share › LocalFiles**, then pick a device and a folder.

### iPhone

Apple only lets signed apps run on an iPhone. A free Apple ID is enough.

**Option A: build with Xcode on your Mac (recommended)**
1. Install Xcode from the App Store, and XcodeGen: `brew install xcodegen`.
2. `git clone https://github.com/Ahmadkhattak1/localfiles && cd localfiles/apple && xcodegen generate && open LocalFiles.xcodeproj`
3. Select the **LocalFiles-iOS** target › **Signing & Capabilities**:
   - **Team**: your Apple ID (add it in Xcode › Settings › Accounts if needed). It shows as *Personal Team*.
   - **Bundle Identifier**: change it to something unique, for example `com.yourname.localfiles`.
4. Plug in the iPhone, trust the computer, and turn on **Settings › Privacy & Security › Developer Mode** (the phone restarts).
5. Choose your iPhone as the run destination (top of the Xcode window) and press **Run** (⌘R).
6. First launch on the phone: **Settings › General › VPN & Device Management** › your Apple ID › **Trust**.
7. When LocalFiles asks to find devices on your local network, tap **Allow**.

With a free Apple ID the app expires after 7 days. Press Run in Xcode again to renew it.
A paid Apple Developer account gives one-year signing and TestFlight.

**Option B: sideload the `.ipa`** from Releases with a tool such as Sideloadly or AltStore, which sign it with your Apple ID.

## Using it

1. On each device: open LocalFiles, go to **Share this device**, and turn sharing **on**. Note the PIN (or set your own).
   On a computer, choose which folders to share (the default is your home folder).
2. On the device you're working from, open **Devices**. The others appear within a few seconds.
   Open one and enter its PIN (tick *Remember* so you won't be asked again).
3. Browse and search. Double-click (Mac/Windows) or tap (iPhone) a file to download it. Select several and use **Download**.
   Use **Send here** / **Send files…**, or drag files onto the window, to copy files into the folder you're viewing.
4. **Transfers** shows progress, lets you cancel, and opens finished downloads.

**A device doesn't show up?** Check that both are on the same network and sharing is on. On Windows, check
that the network is *Private* and the firewall allowed LocalFiles. Guest Wi‑Fi and many office networks
stop devices from seeing each other. Then try **Add by IP** with the address shown under *Share this device*, or **Scan network**.

## Security

- To connect, a device must prove it knows the PIN (an HMAC challenge, so the PIN itself never crosses the network).
  After 5 wrong PINs an address is locked out for a while. Changing the PIN signs everyone out.
- Devices can only reach files inside the folders you share; paths and symlinks that lead outside are refused.
- Uploads never overwrite: a file that already exists is saved as `name (1).ext`.
- **Traffic is not encrypted in v0.1.** Use LocalFiles on networks you trust, like your home Wi‑Fi.
- iPhone shares only the app's own folder, because iOS doesn't let apps share the whole phone. Keep the app open
  while other devices use it, because iOS pauses apps in the background.

## Building from source

**Mac / iPhone** (Xcode 15+):
```bash
brew install xcodegen
cd apple && xcodegen generate
xcodebuild test -project LocalFiles.xcodeproj -scheme LocalFiles-macOS -destination 'platform=macOS'
open LocalFiles.xcodeproj    # run LocalFiles-macOS or LocalFiles-iOS
```

**Android** (JDK 17, Android SDK):
```bash
cd android
./gradlew -p core test          # protocol core, plain JVM tests
./gradlew assembleDebug         # app/build/outputs/apk/debug/app-debug.apk
```
`android/core` also has a headless server: `./gradlew -p core installDist` then
`core/build/install/localfiles-core/bin/localfiles-core serve <folder> <pin>`.

**Windows** (.NET 8 SDK):
```powershell
cd windows
dotnet test LocalFiles.Tests
dotnet run --project LocalFiles.App
```

There's also a headless server (`windows/LocalFiles.Cli`, runs on Windows, macOS and Linux):
`dotnet run --project windows/LocalFiles.Cli -- <folder> <pin>`, and `-- --browse` lists the devices it can see.

Every push builds every platform with GitHub Actions (`.github/workflows/build.yml`); the files are on each run's
page under *Artifacts*. Publishing a Release is manual: *Actions › Build and release › Run workflow*, tick *publish*.
It publishes the version in `VERSION`. CI also runs the Swift
client against the C# server to check the two implementations agree.

## Layout

```
apple/      Swift: Shared/ (server, client, Bonjour, SwiftUI screens), Tests/, project.yml (XcodeGen)
windows/    C#: LocalFiles.Core (server, client, mDNS, transfers), LocalFiles.App (WPF),
            LocalFiles.Cli (headless server), LocalFiles.Tests, installer/ (Inno Setup)
android/   Kotlin: core/ (protocol: TLS identity, server, client, sync; JVM-tested), app/ (Compose UI, NSD, service)
docs/       PROTOCOL.md: the wire protocol every app implements
```

The first prototype (Flutter) is kept on the `flutter-prototype` branch for reference.
