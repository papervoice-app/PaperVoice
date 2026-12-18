# Installing PaperVoice

A shorter version of this guide is on the website: [papervoice-app.github.io/install](https://papervoice-app.github.io/install/).

PaperVoice is not on the App Store. You install it with your own free Apple ID, which signs apps for 7 days at a time. You need an iPhone or iPad on iOS or iPadOS 26 or later, and a computer for the first install.

| Your computer | Guide |
|---|---|
| Mac | [install-mac.md](install-mac.md): SideStore, AltStore, or building with Xcode and renewing automatically |
| Windows | [install-windows.md](install-windows.md): SideStore, AltStore or Sideloadly |

Every route ends with the same two steps on the iPhone or iPad:

1. **Trust your Apple ID.** Settings → General → VPN & Device Management, tap your Apple ID, tap **Trust**.
2. **Turn on Developer Mode** if iOS asks for it. Settings → Privacy & Security → Developer Mode, then restart and confirm.

Your papers, books, highlights and settings stay on the device when the 7-day signature runs out. Renew it and the app opens again with everything in place.

The release files are:

- SideStore and AltStore source: `https://github.com/papervoice-app/PaperVoice/releases/latest/download/altstore-source.json`
- The app itself: [`PaperVoice.ipa`](https://github.com/papervoice-app/PaperVoice/releases/latest/download/PaperVoice.ipa)

## Sharing links to PaperVoice

PaperVoice adds an **Add Paper from Link** action to the Shortcuts app. To put it in the share sheet:

1. Open **Shortcuts**, tap **+**, and add the **Add Paper from Link** action.
2. Tap the shortcut's info button, turn on **Show in Share Sheet**, and set it to receive **URLs** and **Text**.
3. Set the action's **Link** to **Shortcut Input**.

In Safari or any app, tap **Share** on a paper page, arXiv link or DOI and pick the shortcut. PaperVoice opens with the link filled in. You can also say "Add a paper to PaperVoice" to Siri.

## Free Apple ID limits

- **3 apps.** A free account can have 3 sideloaded apps installed at once, and SideStore counts as one of them.
- **10 app IDs a week.** PaperVoice has no extensions (sharing links in uses a Shortcut, not a Share extension), so it uses one.
- **No iCloud capability.** Free accounts can't sign iCloud entitlements, so PaperVoice syncs through a folder you pick in Files: **Settings → Choose Sync Folder**, then choose a folder in iCloud Drive on each device. Single papers can also be AirDropped as `.papervoice` files.

## Publishing a release

Push a version tag:

```bash
git tag v1.2.0 && git push origin v1.2.0
```

`.github/workflows/release.yml` builds an unsigned IPA on a macOS runner with `App/scripts/build-ipa.sh`, writes `altstore-source.json` with `App/scripts/altstore-source.py`, and attaches both to the release. The source URL above always points at the newest release. The workflow can also be started by hand from the Actions tab with a version number.

## Troubleshooting

- **"The bundle identifier cannot be registered to your development team".** Another Apple ID registered that ID. Pass `BUNDLE_ID=com.yourname.papervoice`.
- **"Developer Mode is disabled".** Turn it on in **Settings → Privacy & Security → Developer Mode**, restart, unlock.
- **"No iPhone or iPad found".** Unlock the phone, check it is on the same Wi-Fi or plugged in, and run `xcrun devicectl list devices`. A phone that has never been connected by USB to this Mac won't appear over Wi-Fi.
- **"Device is locked" during install.** Unlock the phone and run `make auto-deploy-now` or `make device` again.
- **App closes right after launch.** The profile is not trusted yet (**Settings → General → VPN & Device Management**) or it has expired; run `make auto-deploy-now`.

## On-device equation model (optional)

PDF equations can be read on the device with MinerU2.5-Pro (4-bit, about 640 MB), so no Gemini key is needed.
Copy a folder named exactly `MinerU2.5-Pro-4bit` (it holds `config.json`, `tokenizer.json` and `model.safetensors`) into
PaperVoice > Import in the Files app, or into the app's `Documents/Import` with Finder file sharing. The app moves it to
Application Support at the next launch, and Settings > AI Model > On-device equation model shows it as installed.
It does not run in the iOS Simulator.
