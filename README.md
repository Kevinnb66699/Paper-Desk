# Paper Desk

[简体中文](README.zh-CN.md)

Paper Desk is a macOS app for managing PDFs and handwritten notes on the Sony DPT-RP1 and DPT-CP1.

## Install

Download the `.dmg` from GitHub Releases, open it, and drag **Paper Desk** to **Applications**. The prebuilt app requires an Apple silicon Mac running macOS 14 or later. It includes its Python runtime. This release is ad hoc signed and has not been notarized by Apple. [GitHub Releases](https://github.com/Kevinnb66699/Paper-Desk/releases/latest)

Paper Desk uses your preferred supported language. To choose English or Simplified Chinese for this app, open **System Settings → General → Language & Region → Applications**, add **Paper Desk**, and select the language. Quit and reopen the app to apply the change. [Apple’s app language instructions](https://support.apple.com/guide/mac-help/change-the-system-language-mh26684/mac)

Starting with version 1.4, the GitHub build checks for new versions of Paper Desk in the background. You can also choose **Paper Desk → Check for Updates…**. Paper Desk asks before installing a verified update and relaunching. [Signed update feed](https://deskmotion.jiling.chat/paper-desk/appcast.xml)

## Connect and transfer files

1. Connect your Mac and Digital Paper to the same reachable network. Open Paper Desk and click **Connect to Digital Paper** to discover your device, or enter its IP address. For first-time setup, enter the IP address, click **Pair Device**, and enter the PIN shown on Digital Paper. Paper Desk can reuse compatible pairing credentials already on your Mac.
2. **Notes** shows PDFs in `Document/Note` and its subfolders. Select **All PDFs** to browse every PDF, or use the folder tree to narrow the list. Select files to export them, or clear the selection to export the displayed list. The installed app defaults to `~/Documents/Paper Desk`, and you can choose another folder.
3. Click **Upload PDFs…** to send one or more PDFs. Choose the destination folder and enter the PIN if Paper Desk asks you to verify the device. It checks each upload against the copy on the reader and skips files with duplicate names.

You can create and delete folders, rename or delete files, move files between folders, and convert a PDF into a native note. **Archive…** is a shortcut to `Document/Archive` when that folder exists. Deleting a folder also deletes its contents.

## Device controls

- **Network Settings…** finds devices, checks connectivity and pairing, and shows device status, nearby Wi-Fi networks, and the reported pen battery level.
- **Device Wi-Fi** configures open networks, WPA2 Personal, and enterprise networks using PEAP/MSCHAPv2 or EAP-TLS. Use the credentials and CA certificate supplied for your network. Digital Paper may switch networks as soon as it saves a new configuration. [Sony network configuration guide](https://helpguide.sony.net/dpt/rp1/v1/en/contents/TP0001178281.html)
- **System Time…** reads the device time and lets you sync it to your Mac or set it manually.
- **Screenshot → Capture Digital Paper Screen** copies the current Digital Paper screen to the Mac clipboard. You can also use the camera icon in the menu bar.

## Build from source

Install `uv` and the Xcode Command Line Tools. From the project directory, run `bash mac_app/build.sh`. The script builds `Paper Desk.app` for the architecture of your Mac.

To enable Sparkle in a source build, supply an HTTPS appcast URL in `PAPER_DESK_UPDATE_FEED_URL` and its EdDSA public key in `PAPER_DESK_UPDATE_PUBLIC_KEY`. You can pass the pinned Sparkle archive in `PAPER_DESK_SPARKLE_ARCHIVE` for an offline build. Keep the corresponding signing key on the release Mac and publish the signed appcast after the signed installer is available at its HTTPS URL. [Sparkle’s publishing guide](https://sparkle-project.org/documentation/publishing/)

## Export from the command line

Run these commands from the project directory with the Mac and Digital Paper on the same reachable network. For first-time pairing, enter the PIN displayed on Digital Paper when the command prompts you.

```sh
uvx --from 'dpt-rp1-py==0.1.20' dptrp1 register
```

If discovery fails, check the IP address in the device’s Wi-Fi settings and use `--addr` with the actual address. `192.0.2.23` is an example.

```sh
uvx --from 'dpt-rp1-py==0.1.20' dptrp1 --addr 192.0.2.23 register
PAPER_DESK_LANGUAGE=en uv run export_notes.py --addr 192.0.2.23 --list
```

By default, the export script downloads PDFs marked as notes under `./exports` and preserves the device’s folder structure. Select a folder or a specific PDF with `--source`. Pass `--overwrite` to replace local files with matching names.

```sh
PAPER_DESK_LANGUAGE=en uv run export_notes.py --list
PAPER_DESK_LANGUAGE=en uv run export_notes.py
PAPER_DESK_LANGUAGE=en uv run export_notes.py --source 'Document/Note' ./my-notes
PAPER_DESK_LANGUAGE=en uv run export_notes.py --source 'Document/Course/Handout.pdf'
```

## Acknowledgments

- Paper Desk uses the community-maintained Python client to communicate with Sony Digital Paper. [janten/dpt-rp1-py](https://github.com/janten/dpt-rp1-py)
- The app’s device protocol work draws on the community-maintained interface documentation. [DPT-RP1/DigitalPaperApp](https://github.com/DPT-RP1/DigitalPaperApp) · [Device API reference](https://github.com/DPT-RP1/DigitalPaperApp/blob/master/doc/endpoints.json)
- Sparkle handles signed in-app updates on macOS. [Sparkle](https://sparkle-project.org/)
