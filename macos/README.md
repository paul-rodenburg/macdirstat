# MacDirStat

The native macOS version of WinDirStat. It is written in Swift with SwiftUI and AppKit and runs on Apple silicon and Intel Macs with macOS 26 or later. It uses the macOS 27 design where available, with Liquid Glass controls and a layered app icon.

## Install

Open the `.dmg` from [GitHub Releases](https://github.com/paul-rodenburg/macdirstat/releases) and drag the app to **Applications**. Without a paid Apple Developer signature, macOS blocks the first launch. Open the app once, close the message, then choose **System Settings → Privacy & Security → Open Anyway**.

macOS keeps Mail, Photos and other personal folders closed to apps. To include them, turn on MacDirStat in **System Settings → Privacy & Security → Full Disk Access**. **Settings → General** opens that page.

## Use

Choose disks or folders in the start window, drop them on the window or the Dock icon, or use **Services → Scan with MacDirStat** in Finder.

- **All Files** shows every folder by size. **Largest Files** and **Search Results** list files from the whole scan. Right-click the column titles to choose columns.
- Folders, sizes and the graph fill up during a scan. A ring shows how much of a folder is scanned, and its sizes stay gray until it is complete. You can already open folders and files.
- The graph can be a treemap, sunburst or flame graph. Click an item to select it in the list, and double-click to zoom in. Select a file type to highlight it.
- **Duplicates** compares full file contents. Choose SHA-256, SHA-384 or SHA-512 in **Settings → General**. **Select Extra Copies** keeps the oldest file of each group. **Share Storage** replaces the copies with APFS clones, so all files stay and use the space once.
- **Permissions** finds items that everyone can change, that run as another user or that have an unexpected owner. **Live Changes** shows files as they change.
- **Clean Up** moves items to the Trash, deletes them, removes empty folders and runs your own commands from **Settings → Cleanups**. System folders are protected.
- Deleting runs in the background, one item at a time, with its progress at the bottom of the window. You can stop it, delete more items and keep using the app.
- **Add to Deletion Queue** is optional and collects items without deleting them. Review them under **Deletion Queue**, which is in the sidebar while it has items, choose the Trash or immediate deletion, then click **Start Deletion**.
- **Scan MTP Device** in the File menu scans Android phones, cameras and other MTP devices over USB. These scans are read-only.
- The app is in the same 25 languages as WinDirStat. **Settings → General** changes the language right away.

Sizes are the space used on disk. Hard links count once. So do parts that APFS clones share: the first file gets them, and an icon marks the files that share storage. Deleting only one of those files frees less than its file size. Snapshots can also keep the storage of deleted files in use. Files that are only in iCloud or another cloud service count as zero and are never downloaded. **Unknown** is the used space that a scan can’t attribute to files.

Reports use WinDirStat’s CSV and JSON columns. You can open reports from Windows, too.

These Windows features are not included: recovery of deleted files and NTFS tools.

## Command line

```sh
app="/Applications/MacDirStat.app/Contents/MacOS/MacDirStat"
"$app" --help
"$app" --save-to "$HOME/Desktop/scan.csv" "$HOME/Downloads"
"$app" --save-dupes-to "$HOME/Desktop/duplicates.json" --minimum 1000000 "$HOME/Downloads"
```

The exit status is 0 on success, 1 on failure and 2 if some folders could not be read.

## Build and test

Install Xcode 27 and run these commands from the repository root. The first build downloads pinned versions of Sparkle, libmtp and libusb.

```sh
./macos/build.sh --dev
open macos/.build/MacDirStat.app
./macos/Tests/run.sh
./macos/Tests/updates.sh
```

Use `--native` instead of `--dev` for a faster build for this Mac’s processor. Both options build only the local app, which can check for releases but can’t install them. The version comes from the first version heading in [versions.md](versions.md).

## Build a GitHub release

1. If this is your first release, run `./macos/build.sh --dev` to download Sparkle. Then create the update key once.

   ```sh
   ./macos/.build/sparkle/bin/generate_keys
   ```

   The private key stays in your Keychain. If you already use Sparkle for another app on this Mac, the command keeps that key and both apps share it. Back it up with `generate_keys -x FILE` and keep that file outside the repository. Installed apps only accept updates signed with this key.
2. Put the current version at the top of [versions.md](versions.md). Run the following command to build the local app and both release files. Finder opens briefly to arrange the disk image.

   ```sh
   ./macos/build.sh
   ```

   Use `--release` for just the release files. The GitHub tag defaults to the version heading, such as `1.1`. If you plan to use a different tag, pass it when building, for example `--tag v1.1`, so the signed feed points to the right download.

3. Attach both files to the GitHub release without renaming them. For version 1.1, the build writes `MacDirStat-1.1.0-macOS.dmg` and `appcast.xml` to `macos/.build/releases/1.1.0/`. The updater uses the three-part build number in the filename and checks the signatures of both files.

The app looks for the newest GitHub release that has both files. **Settings → Updates** can also go back to an earlier version.

With a paid Apple Developer account, set `MACOS_SIGN_IDENTITY` to the Developer ID Application identity and `MACOS_NOTARY_PROFILE` to a notarytool Keychain profile. The release build then signs and notarizes the app and disk image, and macOS no longer blocks the first launch.
