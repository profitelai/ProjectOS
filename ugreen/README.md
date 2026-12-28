# ProjectOS for UGREEN NAS

The two-panel file manager of ProjectOS as a web app that runs on the NAS, packaged for the UGREEN App Center.

## What it does

- Two panels: open, tick (Space), copy (F5), move (F6), new folder (F7), delete (F8), zip (F9), download (F3).
- Copy only if newer is on by default: an older file never replaces a newer one.
- **Nothing is erased.** A deleted file, and a file replaced by a copy, go to `ProjectOS Recycle` at the top of its shared folder.
- Find a folder by project or domain name. Save folders to Projects (remembered by the browser).
- A password, and only the folders you choose at install.

Not here yet: the Claude chat, dictation, signing in with the NAS account. Passwords travel unencrypted on your home network, so do not open this port to the internet.

## Try it on a computer

```bash
PROJECTOS_PASSWORD='choose-one' PROJECTOS_HOST=127.0.0.1 PROJECTOS_SHARES="Test=/path/to/a/folder" python3 server/web.py
```

Then open http://localhost:8765. Tests: `python3 -m unittest discover -s tests`.

## Put it on the NAS

From UGREEN's developer documentation (https://developer.ugnas.com/us/doc/backend/quick-start/prepare):

1. Sign in to the Developer Center, open **Device Signature Application** and send the NAS administrator username, serial number and the MAC address of network adapter 1 (Control Panel > About).
2. When it is approved, rename the file to `ugdev.sig` and put it at the top of that administrator's Personal Folder.
3. In **App Center > Settings > App Development Settings**, click **Authorize** (UGOS 1.16 or later).
4. Download `ugcli-linux-amd64` (version 1.1.0.31) from the developer site, then run `./build-upk.sh /path/to/ugcli-linux-amd64`.
5. In **App Center**, choose manual install, pick the `.upk`, then choose the folders and the password.

UGOS needs 1.13 or later, with the Docker app installed.
