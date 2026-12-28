# ProjectOS for UGREEN NAS

A two-panel file manager that runs on your NAS and opens in a browser. Copy, move, zip and find project folders where the files are, without dragging them through your computer.

![ProjectOS on a NAS: two panels, with two files ticked](docs/screenshot.png)

*Shown with sample folders.*

**[Download the package (.upk)](https://github.com/profitelai/ProjectOS/releases/tag/ugreen-v0.1.0)**: version 0.1.0, a pre-release. It has been run locally in the same container the NAS would use, but **not yet installed on a NAS**.

## What it does

- Two panels: open, tick (Space), copy (F5), move (F6), new folder (F7), delete (F8), zip (F9), download (F3).
- Copy only if newer is on by default: an older file never replaces a newer one.
- **Nothing is erased.** A deleted file, and a file replaced by a copy, go to `ProjectOS Recycle` at the top of its shared folder.
- Find a folder by project or domain name. Save folders to Projects (remembered by the browser).
- A password, and only the folders you choose at install.

Not here yet: the Claude chat and dictation of the Mac app, and signing in with the NAS account. Passwords travel unencrypted on your home network, so do not open this port to the internet.

## Requirements

- A UGREEN NAS with an x86_64 processor, UGOS 1.13 or later, and the Docker app installed.
- UGREEN's developer authorization for your device, because the package is not in the App Center store.

## Install on the NAS

From [UGREEN's developer documentation](https://developer.ugnas.com/us/doc/backend/quick-start/prepare):

1. Sign in to the Developer Center, open **Device Signature Application** and send the NAS administrator username, serial number and the MAC address of network adapter 1 (Control Panel > About).
2. When it is approved, rename the file to `ugdev.sig` and put it at the top of that administrator's Personal Folder.
3. In **App Center > Settings > App Development Settings**, click **Authorize** (UGOS 1.16 or later).
4. Download the `.upk` from the [release](https://github.com/profitelai/ProjectOS/releases/tag/ugreen-v0.1.0).
5. In **App Center**, choose manual install, pick the `.upk`, then choose the folders and a password (8 characters or more).

## Build the package yourself

You need Docker and UGREEN's `ugcli-linux-amd64` (version 1.1.0.31, from the developer site):

```bash
./build-upk.sh /path/to/ugcli-linux-amd64
```

## Try it on a computer

```bash
PROJECTOS_PASSWORD='choose-one' PROJECTOS_HOST=127.0.0.1 PROJECTOS_SHARES="Test=/path/to/a/folder" python3 server/web.py
```

Then open http://localhost:8765. Tests: `python3 -m unittest discover -s tests`.

## License

MIT, the same as the rest of this repository. See [LICENSE](../LICENSE).
