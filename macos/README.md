# MacDirStat

The native macOS version of WinDirStat. It is written in Swift with SwiftUI and AppKit and runs on Apple silicon and Intel Macs with macOS 26 or later. It uses the macOS 27 design where available, with Liquid Glass controls and a layered app icon.

## Install

Open the `.dmg` from [GitHub Releases](https://github.com/paul-rodenburg/macdirstat/releases) and drag the app to **Applications**. Without a paid Apple Developer signature, macOS blocks the first launch. Open the app once, close the message, then choose **System Settings → Privacy & Security → Open Anyway**.

The welcome screen introduces five features on first launch. To see it again, choose **Settings → General → Welcome to MacDirStat → Show**.

You can scan without Full Disk Access. macOS may leave out protected folders such as Mail and Photos. Full Disk Access lets MacDirStat read and change protected files.

## Set up Full Disk Access

1. Choose **Help → Full Disk Access** in MacDirStat. The same guide opens from **Settings → General → Full Disk Access → Open Settings**. It stays beside System Settings.
2. On macOS 27.3 or later, click **Full Disk Access** in **Privacy & Security**. Earlier versions open the list directly.
3. Click **+** below the list to bring up the **Open** dialog. Drag the MacDirStat icon from the guide into that dialog, then click **Open**. You can also select MacDirStat from Applications. If MacDirStat is already listed, turn on its switch instead.
4. On macOS 27.3 or later, you may be offered access to individual folders. For full access, choose **Bypass System Protections** if prompted. Review every option and click **OK** for each one. Click **Turn On Full Disk Access**.
5. If asked, authenticate and click **Modify Settings**. Choose **Quit & Reopen** if prompted, then scan again.

[Apple explains the permissions and how to change or remove them](https://support.apple.com/en-us/149699).

## Use

Choose disks or folders in the start window, drop them on the window or the Dock icon, or use **Services → Scan with MacDirStat** in Finder. A disk or folder that you choose again opens without scanning if it is less than 6 hours old and MacDirStat stayed open. **Refresh** reads what changed since then.

- **All Files** shows every folder by size. **Largest Files** and **Search Results** list files from the whole scan. Right-click the column titles to choose columns.
- Folders, sizes and the graph fill up during a scan. A ring shows how much of a folder is scanned, and its sizes stay gray until it is complete. You can already open folders and files.
- The graph can be a treemap, sunburst or flame graph. Click an item to select it in the list, and double-click to zoom in. Select a file type to highlight it.
- **Duplicates** compares full file contents. Choose SHA-256, SHA-384 or SHA-512 in **Settings → General**. **Select Extra Copies** keeps the oldest file of each group. **Share Storage** replaces the copies with APFS clones, so all files stay and use the space once.
- **Duplicates → Folders** finds whole folders with the same files and subfolders. Folders with items that can’t be read or are only in the cloud are left out.
- **Duplicates → Similar Photos** finds bursts, edited versions and other sizes of a photo. The comparison happens on your Mac. Photo libraries, apps, hidden folders and photos that are only in the cloud are left out. **Select Extra Copies** keeps the largest photo of each group.
- Press ⌘K for the **Command Palette**, which finds commands, settings, recent scans, and folders and files in the open scan. Drag its top row to move it, drag an edge to resize it, or double-click an edge to reset it. Press ⌘T for a new tab.
- **Finder tags** appear behind names. Right-click an item to change them, or search for a tag in the search options.
- **Free Up Space** suggests files to delete until your goal is reached. **Uninstall Apps**, **Developer Cleanup** and **Old Downloads** search for one kind of file. Old Downloads goes by the last use or the date a file was added. Nothing is deleted until you review the list and confirm.
- **What Is This?** in the inspector explains known files and folders and whether they are safe to delete. **Categories** shows sizes by kind, such as photos, apps and code.
- Protected folders in Settings are never deleted, moved or changed. Scans can hide their contents, and their size still counts.
- Scanning the same location again only reads folders that changed. **Scan Everything Again** reads all of them.
- **Add Server…** scans a server or storage device over SSH without mounting it. It uses the SSH program of macOS, including your keys and settings in `~/.ssh`.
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

Use `--native` instead of `--dev` for a faster build for this Mac’s processor. Both options build only the local app. Automatic updates are off in development builds. A manual restore replaces the development copy with the verified release app, which uses the release app’s preferences. The version comes from the first version heading in [versions.md](versions.md).

## Build a GitHub release

1. If this is your first release, run `./macos/build.sh --dev` to download Sparkle. Then create the update key once.

   ```sh
   ./macos/.build/sparkle/bin/generate_keys
   ```

   The private key stays in your Keychain. If you already use Sparkle for another app on this Mac, the command keeps that key and both apps share it. Back it up with `generate_keys -x FILE` and keep that file outside the repository. Installed apps only accept updates signed with this key.
2. Create the signing certificate once. It is free and needs no Apple Developer account.

   ```sh
   ./macos/certificate.sh ~/MacDirStat-signing.p12
   ```

   macOS links Full Disk Access to the signature of an app. Without a certificate every build counts as a new app. With it, all versions have the same identity and users keep their access when they update. Users who come from a version without the certificate give access one last time. Commit `macos/certificate.sha1`, which only holds the fingerprint. Keep the backup file and its password safe: with another certificate, every user has to give access again. To build releases on another Mac, open the backup there. The first time, macOS asks whether `codesign` may use the key; choose **Always Allow**.
3. Put the current version at the top of [versions.md](versions.md). Run the following command to build the local app and both release files. Finder opens briefly to arrange the disk image.

   ```sh
   ./macos/build.sh
   ```

   Use `--release` for just the release files. The GitHub tag defaults to the version heading, such as `1.1.1`. If you plan to use a different tag, pass it when building, for example `--tag v1.1.1`, so the signed feed points to the right download.

4. Attach both files to the GitHub release without renaming them. For version 1.1.1, the build writes `MacDirStat-1.1.1-macOS.dmg` and `appcast.xml` to `macos/.build/releases/1.1.1/`. The updater uses the three-part build number in the filename and checks the signatures of both files.

The app looks for the newest GitHub release that has both files.

With a paid Apple Developer account, set `MACOS_SIGN_IDENTITY` to the Developer ID Application identity and `MACOS_NOTARY_PROFILE` to a notarytool Keychain profile. The release build then signs and notarizes the app and disk image, and macOS no longer blocks the first launch.

## Restore or reinstall

Open **Settings → Updates → Earlier versions → Choose Version**. Save any open scans you want to keep before restarting.

- Choose an older version and click **Restore** to download and verify that release. MacDirStat restarts with automatic updates off. This keeps your saved data.
- Select **Current version → Fresh Install** and confirm **Erase and Reinstall** to start over. MacDirStat uses the published installer when available. Offline or unpublished builds and development builds use a verified copy of the running app.
- A fresh install clears this app’s preferences, caches, history, schedules, login item and saved cloud connections, including their Keychain credentials. Scanned files, exported reports and macOS privacy permissions stay in place.
