<div align="center">

<img src="docs/icon.png" width="150" alt="FlashDown icon" />

# FlashDown

**A browser and a download manager in one app, built for speed.**
Safari's calm, Chrome's tabs, Opera's built-in blocker, and a turbo downloader that pulls every file over many connections at once.

[![Build IPA](https://github.com/jakebway/FlashDown/actions/workflows/build.yml/badge.svg)](https://github.com/jakebway/FlashDown/actions/workflows/build.yml)
![Platform](https://img.shields.io/badge/iOS-17%2B-2E7BFF?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-FFC83D?logo=swift&logoColor=white)
![Ads](https://img.shields.io/badge/ads-none-34A853)

[**Download the latest IPA**](https://github.com/jakebway/FlashDown/releases/latest/download/FlashDown.ipa)

</div>

---

## Why FlashDown

| | |
|---|---|
| ⚡ **Turbo downloads** | Every file is cut into small pieces and fetched over up to 32 separate connections at once, then stitched back together on disk. |
| 🚫 **No ads, no pop-ups, no redirects** | An EasyList-based blocker filters ads before they load. Pages that weren't touched can't open pop-ups, hijack the tab, or bounce you to another site. |
| 🧭 **A real browser** | Tabs with previews, private tabs, bookmarks, history, find in page, desktop-site mode, pull to refresh. Google is your home page. |
| 🎬 **Video downloader** | Finds the videos a page is playing (direct MP4s and HLS streams), lets you pick a quality, and saves them with the turbo engine. |
| 📲 **Rescue slow Safari downloads** | One tap sends a link from Safari to FlashDown (see below). |
| 📁 **Files-friendly** | Everything lands in **Files › On My iPhone › FlashDown › Downloads**, plus a built-in file browser to preview, share, rename and delete. |
| 🔋 **Keeps going** | Optional background mode keeps big downloads running when you leave the app. Pause and resume survive a relaunch. |

## The turbo engine

```mermaid
flowchart LR
    A[Link] --> B{Server supports<br/>byte ranges?}
    B -- yes --> C[Cut into 1-6 MB pieces]
    C --> D1[Connection 1]
    C --> D2[Connection 2]
    C --> D3[... up to 32]
    D1 --> E[(One file on disk<br/>written with pwrite)]
    D2 --> E
    D3 --> E
    B -- no --> F[Single fast stream] --> E
```

- **Ramps up by itself.** Starts with 8-12 connections and keeps adding more while the total speed rises. The moment a server pushes back, it settles at what the site allows.
- **Separate connections.** Each one has its own session, so they are real parallel TCP connections even over HTTP/2.
- **No slow tail.** Small pieces mean the last ones finish together. A connection that crawls for a few seconds is dropped and its piece restarts on a fresh one.
- **Lock-free disk writes.** All connections write straight into the pre-sized file at their own offsets.
- **Resumable.** The piece map is saved, so a paused or interrupted download continues exactly where it stopped, even after the app is closed.
- **Runs in the background.** While downloading, an inaudible audio loop keeps iOS from suspending the app (toggle in Settings).
- **Logged-in downloads work.** Links tapped in the browser carry the page's cookies and referrer to the engine.

## Sending downloads from Safari

There are two ways, both without leaving Safari for long:

1. **Copy Link.** Long-press a download link in Safari › **Copy Link** › open FlashDown. A banner offers to download it immediately.
2. **The FlashDown button.** In FlashDown go to *Settings › Send downloads from Safari › Copy the Safari button*, then save it as a Safari bookmark (the steps are in the app). On any download page tap *Bookmarks › FlashDown* and the link jumps straight into FlashDown.

You can also open `flashdown://get?url=<link>` from anywhere.

## Inside the browser

- **Download links are caught automatically.** Tap a file link and it goes to the turbo engine instead of crawling along in the page.
- **Downloads work like Safari.** Tap a file link and it lands in FlashDown. Press and hold any video on a page to download or play it.
- **Built-in video downloader.** FlashDown watches what the page loads, so a video shows up under *Videos & audio* as soon as it starts playing. Direct files (MP4, WebM, MP3...) go straight to the turbo engine. Streaming videos (HLS / `.m3u8`) are offered in every quality, fetched piece by piece over many connections, decrypted when they use standard AES-128, and joined into one file (`.mp4` for fragmented-MP4 streams; MPEG-TS streams with H.264 video and AAC audio are converted to MP4 on the phone, without re-encoding, so they play in the built-in player).
- **Hold a video to save it.** Press and hold any video on a page to download it (or play it) straight from the pop-up.
- **Built-in player & video library.** A *Videos* tab lists everything you've downloaded with thumbnails and durations. The player has Picture in Picture, AirPlay, speed control, background audio and remembers where you stopped. Videos can also be streamed from the page before you download them.
  Not supported: copy-protected (DRM) streams, MPEG-DASH, and videos the page assembles in memory (`blob:`).
- **Redirect and pop-up guard.** Only a page you actually touched can open a new window or change the tab's site. Blocked attempts show a banner with an *Open anyway* button. Scripted `alert()` spam is silenced too.
- **Looks like Safari to websites**, so sites don't serve in-app-browser junk.

## Get it on your iPhone

No computer needed.

1. Open **Releases** and download `FlashDown.ipa`.
2. Open it with **FlareStore** (or any sideloader) to sign and install.

There is only ever **one release**. Every build replaces the previous one.

### Building it yourself

GitHub › **Actions** › **Build IPA** › **Run workflow**. About 5-8 minutes later the new IPA is in Releases. The workflow also runs on every push to `main`.

## Project layout

```
FlashDown/
├── App/            App entry point
├── Core/           Download manager, turbo engine, ad shield, browser tabs
├── Views/          Browser, download manager, files, settings
└── Resources/      App icon, ad-blocking filter lists
Scripts/
├── build-ipa.sh    Unsigned IPA build used by the workflow
└── make_icon.py    Regenerates the app icon
project.yml         XcodeGen project definition
```

## Credits

Ad filter lists are derived from [EasyList](https://easylist.to) (CC BY-SA 3.0 / GPLv3+).
