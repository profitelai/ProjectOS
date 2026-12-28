# ProjectOS

A two-panel file manager for your projects: copy, move, zip and find folders, and never lose your place.

| Edition | Runs on | Get it |
| --- | --- | --- |
| **Mac app** | macOS 13 or newer | Build it from this folder, [steps below](#install) |
| **UGREEN NAS app** | UGREEN NAS (x86_64), UGOS 1.13 or later, with Docker | [Download 0.1.1](https://github.com/profitelai/ProjectOS/releases/tag/ugreen-v0.1.1) (pre-release), [details](ugreen/README.md) |

![The UGREEN NAS edition: two panels, with two files ticked](ugreen/docs/screenshot.png)

*The UGREEN NAS edition, shown with sample folders.*

# ProjectOS for Mac

Your home base for projects and files on a Mac: two panels to copy and move between folders, a **Projects** tree so you never lose your place, and Claude built in to find, sort and tick things for you.

ProjectOS grew out of FastCopy, the Windows copy tool in this repository. It keeps the same two panels and the same keys.

![ProjectOS for Mac: two panels, and Claude ticking a PDF and a spreadsheet after being asked in plain words](docs/mac-screenshot.png)

*The Mac app with sample folders and a real answer from Claude.*

## AI built in

Type or say what you want, such as *"tick the PDF and Excel files on the left and show the biggest first"*. Claude answers, ticks, sorts and opens folders, and can build your Projects tree. You still press the key that copies, moves or deletes. It runs on your own Claude plan through the Claude CLI, with no API key, and it sees names, sizes and dates, never what is inside a file. Setup: [Ask Claude](#ask-claude).

## Install

**You need:** a Mac with macOS 13 or newer, and Xcode or the Xcode command line tools (to build it once).

1. Download this repository and open Terminal in its folder.
2. Run `./build.sh install`.
3. Open **ProjectOS** from your Applications folder.

The first time you open Desktop, Documents, Downloads or an external disk, macOS asks if ProjectOS may read it. Click **Allow**.

## Use

1. Open your source folder on one side and your destination on the other.
2. Tick what you want, or press **Space** on each file. Ticked files turn red.
3. Press **F5** to copy, **F6** to move, **F8** to delete or **F9** to zip. On a MacBook, hold **fn** with the F key, or click the buttons along the bottom.

Click a column header to sort by **Name**, **Ext**, **Size** or **Date**. Click it again to turn the order round. Size starts with the biggest and Date with the newest; folders always stay above files.

| Key | What it does |
| --- | --- |
| Return | Open the folder or file |
| Delete | Go up one folder |
| Tab | Switch to the other side |
| Space | Tick or untick a file |
| Right-click | A menu for that item: open, copy, paste, copy path, size, Finder, Claude, Trash |
| Cmd+F | Find folders by project or domain name |
| Shift+Cmd+F | Search history |
| Cmd+C / Cmd+V | Copy files to the clipboard / paste them into the folder you are in |
| Option+Cmd+C | Copy the path as text |
| F2 | Refresh both sides |
| F3 / F4 | View / edit in TextEdit |
| F5 / F6 | Copy / move to the other side |
| F7 | New folder |
| F8, or Cmd+Delete | Delete: asks first, then moves the items to the Trash |
| F9 | Zip into the other side |
| Esc | Close the search, or cancel the running copy |
| Cmd+K | Connect to a server or NAS, as in Finder |
| Cmd+J | Ask Claude |

## Find folders

The search box is at the top right. Press **Cmd+F**, type a project or domain name, and every folder with that name shows on the left. Click one and it opens on the right. Press **Return** to open the best match, and again to go and work in it. **Esc** closes the search and the left panel shows its folder again.

- It is a plain search of folder names on this Mac. No AI is used and nothing is sent anywhere.
- Capitals, dashes, dots and spaces do not matter: `bluebird`, `Blue bird` and `blue-bird` find the same folders.
- A domain finds the plain name too: `bluebird.ca` also lists the folders called `Bluebird`. A pasted web address works as well.
- Folders you saved under **Projects** come first, and are also found by the name you gave the shortcut.
- The clock button next to the box is the **history**: your recent searches, and the folders you opened from a search. A click runs the search again or opens the folder.
- In the chat line, click **Search** next to **Claude** and the same box searches folders. You can type or use the mic, then press Return or **Search**.

The first search reads your folder names: the home folder (under a second), then cloud drives and connected disks in the background. macOS may ask to let ProjectOS look in Desktop, Documents and Downloads. The names are kept in `~/Library/Application Support/ProjectOS/index`, so later searches answer at once, and they are read again when they are more than five minutes old or when you press **F2**. Hidden folders, `node_modules`, apps and the system Library are left out. On a slow network disk only the nearest levels are read.

## Right-click menu

Right-click a file or folder:

- **Copy** (Cmd+C) puts it on the clipboard, the way Finder does. **Paste here** (Cmd+V) copies what is on the clipboard into the folder you are in, through the same engine as F5. Files copied in Finder can be pasted here, and the other way round.
- **Copy path** (Option+Cmd+C) puts the full path on the clipboard as text.
- **Get size** adds up everything inside a folder. The answer shows in the status line and in the folder's Size column.
- **Send to Claude** puts the path in the chat box, ready for your question.
- **Open on the other side**, **Show in Finder**, **Add to Projects...** and **Move to the Trash**.

When the item you click is ticked, the menu acts on all ticked items. Right-click empty space for the folder itself: paste, new folder, its path and its size.

## Projects

Above each panel there is a **Projects** button. It holds your project shortcuts as a tree: groups, and in each group the projects. Click a project and that panel jumps to its folder.

- **Find my projects with Claude...** reads the folder names in your home folder and cloud drives, a few levels deep, and Claude sorts them into a project tree.
- **Find projects inside this folder with Claude...** does the same for the folder you are in.
- **Add this folder to Projects...** saves the folder you are in, with a name and a group.
- You can also ask in the chat: "add this folder to my projects under Clients", or "open the Acme project on the right".

A shortcut is only a bookmark inside ProjectOS. Nothing on your disk is created, moved or changed, and removing a shortcut never touches the folder. The list is kept in `~/Library/Application Support/ProjectOS/projects.json`.

For a scan, ProjectOS sends folder names only: no file names and nothing from inside your files. It asks you first.

## Ask Claude

Under the two panels there is a chat line. Type a question and press Return.

- "Tick all the PDFs on the left."
- "Which files here are the biggest?"
- "Open my Downloads folder on the right."

Click the **mic** next to the box to speak your question. The words are written into the box as you talk, with punctuation. The mic stays on until you click it again, and you can type while it is on. Press Return to send. The first time, macOS asks for the Microphone.

On macOS 26 and later the mic uses Apple's on-device speech engine, so your voice does not leave the Mac. It listens in the Mac's language. Older systems use Apple's speech service instead.

Claude can **open a folder**, **tick or untick files** and **build your Projects tree** for you. It cannot copy, move, zip, rename or delete: you press F5, F6, F8 or F9 yourself.

**You need:** the Claude CLI, signed in once. In Terminal:

```bash
npm install -g @anthropic-ai/claude-code
```

```bash
claude auth login
```

How it works, following [claude-cli-setup](https://github.com/profitelai/claude-cli-setup):

- ProjectOS runs `claude -p` on this Mac. It holds no API key, and it removes `ANTHROPIC_API_KEY` from that call, so answers run on your Claude plan and are not billed per token.
- The call runs with all tools switched off, so Claude can only answer in text.
- With each question ProjectOS sends the names, sizes and dates of the items in the two panels (up to 250 a side). File contents are never sent. Untick **Let Claude see both file lists** to send nothing about your folders.
- Pick the model next to Send: Haiku is fastest, Opus thinks longest.
- **Cmd+J** jumps to the chat. **Shift+Cmd+J** or the **Claude chat** button hides it. **Esc** in the chat box stops an answer.

## What is the same as FastCopy on Windows

- Two panels with free space, a queue for the next jobs, and percent, speed and time left.
- **Copy only if newer** is on by default: an older file never replaces a newer one.
- **Mirror** deletes files in the destination folder that are not in the source, so leave it off unless you want that.
- Zip never overwrites an existing zip.
- Hidden files are shown.

## What is different on a Mac

- Volume buttons replace drive letters. **~** is your home folder.
- For a NAS, click **Connect to server** (or press Cmd+K, as in Finder) and type an address such as `smb://MYNAS/share`. macOS connects and asks for the password itself, so it never goes through ProjectOS. The share opens in the panel you were in, and the last ten addresses are remembered.
- Delete goes to the Trash, so you can put things back. Only a disk with no Trash deletes for good, and it asks a second time first.
- Copies between two folders on the same Mac disk are instant, because macOS can share the data on disk until one copy changes.
- A copy that stops halfway never leaves a broken file under the real name.
- The log, when you tick **Write log file**, goes to `~/Library/Logs/ProjectOS`.
- Links are copied as links.

## Measured speed

On a MacBook with Apple silicon and the internal SSD, copying to a second APFS volume, three runs each.

| Test | `cp -R` | ProjectOS |
| --- | --- | --- |
| 3,000 tiny files | 0.51 - 0.53 s | 0.47 - 0.71 s |
| 5,000 files of 16 KB (78 MB) | 1.06 - 1.36 s | 0.77 - 0.89 s |

macOS already copies small files quickly on an SSD, so the gain there is small. Network and NAS copies were not measured.

## Command line

```bash
./projectos copy SOURCE DESTINATION --newer --progress
```

Everything inside SOURCE goes into DESTINATION. Use `move` in place of `copy` to move.

```bash
./projectos find bluebird.ca
```

Lists the folders the search finds for a name, and how long reading the folder names took.

## For developers

- `Sources/Engine.swift`: the copy, move and zip engine (16 threads). No window code.
- `Sources/App.swift`: the window.
- `Sources/Chat.swift`: finds the Claude CLI and runs one question through it. `./projectos ask "question"` checks it from Terminal.
- `Sources/ChatPanel.swift`: the chat strip, the instructions Claude gets, and the open and tick actions.
- `Sources/Projects.swift`: the project shortcuts and the folder-name scan.
- `Sources/Search.swift`: the folder-name index, the matching and the search history. `Sources/SearchUI.swift`: the list of found folders.
- `Sources/Dictation.swift`: the mic. `./projectos transcribe-file RECORDING` runs a sound file through the same engine, and `~/Library/Logs/ProjectOS/dictation.log` records what the mic did (never the words).
- `Sources/UITest.swift`: a scripted check of the window. Run `ProjectOS.app/Contents/MacOS/ProjectOS --ui-test FOLDER`, where FOLDER holds `left` and `right`.
- `tools/make-icon.swift`: draws the app icon.
