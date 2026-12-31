# MacDirStat versions

## 1.3

### New

- Command Palette: press ⌘K to go to any command, setting, scan, folder or file. Drag its top row to move it, or an edge to resize it
- Tabs: press ⌘T or click + in the toolbar to keep several scans in one window. Right-click a folder and choose Open in New Tab or Open in New Window to see it on its own, without another scan
- Duplicates can also find photos that look nearly the same, such as bursts, edited versions and other sizes
- See Finder tags in the lists, change them from the menu of an item and search for them
- MacDirStat now also runs on macOS 14 and 15, with a design that fits those versions

### Improved

- Large scans use about a fifth less memory
- More scans stay open for when you choose them again
- History also shows folders that were only partly deleted
- Full Disk Access stays on after future updates. After this update, turn it on one last time

### Fixed

- A folder was missing from History when you stopped its deletion at the last moment

## 1.2

### New

- Free Up Space suggests what to delete until your goal, such as 20 GB, is reached
- Uninstall Apps removes apps together with their settings, caches and data
- Developer Cleanup finds build results, simulators, Docker images and packages that can be made again
- Old Downloads finds installers, unpacked archives and downloads you no longer use
- Duplicates can also find whole folders with the same contents
- What Is This? explains known files and folders and whether they are safe to delete
- See sizes by category, such as photos, videos, apps, documents and code
- Undo puts back items that you moved to the Trash
- Save searches in the sidebar
- Protect folders so that MacDirStat never deletes, moves or changes anything in them, and optionally hide their contents in scans
- Scan servers and storage devices over SSH (SFTP)
- After a large update, MacDirStat shows what is new
- History under Results shows the files and folders you deleted or moved to the Trash during this session

### Improved

- Scanning the same location again only reads the folders that changed. Turn this off in Settings, or choose Scan Everything Again
- The tools under Clean Up open faster, also when their lists are long
- The lists under Clean Up have their sections at the top, a search field, and a menu to sort and filter them
- New start pages. Tools without options begin as soon as you open them
- Change the smallest size and the time files weren’t used above the results, without searching again
- The lists under Clean Up can also delete immediately, and select or deselect everything at once
- Old Downloads can go by the last use or by the date a file was added
- The same item can’t be in the deletion queue twice, and MacDirStat tells you when an item was already deleted, such as in Finder, and removes it from the list
- A disk or folder opens at once if you scanned it less than 6 hours ago and MacDirStat stayed open
- The toolbar only has buttons that do something in the open view
- Smoother sliders

### Fixed

- Dropping a folder from Finder on the window scans it, and the blue border goes away
- The progress bar stays full when a scan is done, and no longer jumps back to 0%
- Looking for duplicates or old downloads no longer changes when files were last used

## 1.1.3

### Fixed

- The selected item in the sidebar and in Settings is always bold, also when a scan starts or another part of the app opens a page
- Pausing a scan right after it starts no longer highlights two items in the sidebar
- Showing or hiding the sidebar and resizing panes stay smooth while a large graph is visible

## 1.1.2

### Improved

- The Full Disk Access guide now looks like a page of System Settings
- New windows are higher, so New Scan fits without scrolling
- When an update is available, Settings → Updates shows the release notes of every version after yours
- Settings explains the difference between size on disk and file size

### Fixed

- In Arabic, windows, toolbars, sheets and lists now read from right to left
- In Arabic, the divider between the list and the graph beside it follows the pointer
- Corrected the name of the Scanning settings in Japanese and Korean
- Refreshing the scanned folder after a search or a duplicate check no longer crashes the app
- Damaged reports and earlier scans, extremely deep folders and impossible sizes no longer crash the app or keep it busy forever
- Servers that send files from other folders, or the same page again and again, no longer crash or block a cloud scan
- Names that start with an accent or contain line breaks, such as custom folder icons, work in reports, earlier scans and refreshes
- Comparing scans is right when a file and a folder have the same name
- Protected folders are also recognized through links and with other capitals
- A custom cleanup that leaves a program running no longer waits for it
- Large reports open much faster
- Hidden folders stay dimmed after a refresh
- Two deletions started in the same moment always run one after another

## 1.1.1

### New

- Get to know five features on first launch, or open Welcome to MacDirStat again in Settings → General
- Hover over a recent scan in New Scan and click × to remove it from the list without deleting saved comparisons
- Select the current version under Settings → Updates → Earlier versions to reinstall MacDirStat and clear its saved data
- Set up Full Disk Access with a guide beside System Settings. Click + and drag the app icon into the Open dialog. The guide includes the extra confirmations on macOS 27.3 and later

### Fixed

- Restore an earlier release directly from Settings even when automatic updates are unavailable
- Switching languages in Settings will no longer crash the app

## 1.1

### New

- See folders, sizes and the graph while a scan is running, with the progress of each folder
- Compare a scan with an earlier scan or a saved report to see what grew, shrank, appeared or disappeared
- Schedule daily, weekly or monthly scans of the folders you choose
- Get a notification when a disk is almost full or a folder grows by more than the amount you set
- Check free space in the menu bar or with the Free Space widget
- Start MacDirStat at login without opening a window
- Right-click folders or disks in Finder to scan them with MacDirStat
- Use Shortcuts to scan disks and folders, check free space, measure a folder or find its largest files
- The same 25 languages as WinDirStat, which you can switch without a restart
- Delete in the background, with progress, a stop button and a queue
- Collect items in the deletion queue and review them before anything is deleted
- See how much space deleting the queued items together would free, even when files share storage
- Find large files and apps you haven’t used in months, with a choice of size and time limits
- Review settings, caches and other files left behind by apps you removed
- Scan Android phones, cameras and other MTP devices over USB
- Scan S3-compatible storage, Azure Blob Storage and WebDAV without downloading files
- Save server connections and optionally keep their credentials in the Keychain
- Choose iCloud Drive and other synced folders directly in the scan window
- Choose SHA-256, SHA-384 or SHA-512 to find duplicates
- Search the settings, and go back and forward between their pages
- Rest the pointer on a column title to read what it means

### Improved

- Drag the divider below All Files all the way down to hide the graph, then drag it back up to show it again
- Open files and folders while a scan runs, or enter a search to run when it finishes
- Scans of synced folders show full file sizes even when the files are only in the cloud
- Choose the duplicate hash on the command line with `--hash` and see which one was used in the report
- Folders show their real size when files share storage, such as copies made in Finder
- Liquid Glass control to switch between file types and details
- Settings icons have the same spacing and shadow as in System Settings

### Fixed

- The previous item in the sidebar no longer stays bold after you switch views

### Removed

- Storage Age

## 1.0

The first version of WinDirStat for macOS.

### Scan

- Scan disks and folders together, with pause, stop and refresh
- See the real size on disk, with hard links counted once and cloud files left in the cloud
- Skip hidden items, small files or names that match a pattern

### Explore

- Treemap with four layouts, sunburst and flame graph
- Lists of all files, the largest files and file types
- Search by name, wildcard, regular expression, size or owner
- Duplicates, permissions, live changes and storage age

### Clean up

- Move items to the Trash, delete or move them, and remove empty folders
- Turn duplicates into APFS clones that share their storage
- Add your own cleanup commands

### Reports

- Save and open scans as CSV or JSON, also from the command line
