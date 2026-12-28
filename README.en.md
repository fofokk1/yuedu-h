<div align="center">

<img src="App/Assets.xcassets/BrandIcon.imageset/BrandIcon.png" width="112" height="112" alt="阅读H" />

# 阅读H

**Faster book search. Calmer reading.**

A free, open-source iOS / iPadOS novel and ebook reader compatible with Legado book sources.

![iOS / iPadOS 15+](https://img.shields.io/badge/iOS%20%2F%20iPadOS-15%2B-315C50?style=flat-square)
![Swift / SwiftUI](https://img.shields.io/badge/Swift%20%2F%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
[![GitHub Actions IPA Build](https://img.shields.io/badge/GitHub%20Actions-Unsigned%20IPA-2088FF?style=flat-square&logo=githubactions&logoColor=white)](../../actions/workflows/build-ipa.yml)
[![GPL v3](https://img.shields.io/badge/License-GPL%20v3-434d59?style=flat-square)](LICENSE)

[Install](#installation) · [Features](#what-it-does) · [Screenshots](#screenshots) · [FAQ](#faq) · [Changelog](CHANGELOG.md) · [简体中文](README.md)

</div>

阅读H (Reading H) is a native Swift / SwiftUI reading app for iPhone and iPad, derived from Aminark/legado-ios. It supports **Legado (阅读)** book sources, local **TXT / EPUB** books, offline and multi-voice listening, audiobook sources, comics and manga, RSS feeds, migration backups, and book-source import — with no ads, paywalls, or subscriptions.

> **Important**: 阅读H is a reading tool only. It **does not include, host, or distribute any book sources or online libraries**. Bring your own sources, or import local TXT / EPUB files directly.

## Screenshots

<table>
  <tr>
    <td align="center"><a href="docs/images/bookshelf.png"><img src="docs/images/bookshelf.png" width="195" alt="Bookshelf" /></a><br /><sub>Bookshelf</sub></td>
    <td align="center"><a href="docs/images/search.png"><img src="docs/images/search.png" width="195" alt="Multi-source Search" /></a><br /><sub>Search</sub></td>
    <td align="center"><a href="docs/images/reader.png"><img src="docs/images/reader.png" width="195" alt="Day Reader Theme" /></a><br /><sub>Day Theme</sub></td>
    <td align="center"><a href="docs/images/reader-dark.png"><img src="docs/images/reader-dark.png" width="195" alt="Dark Reader Theme" /></a><br /><sub>Dark Theme</sub></td>
  </tr>
</table>

<details>
<summary>More screenshots: Book Sources, Explore, Statistics</summary>

<table>
  <tr>
    <td align="center"><a href="docs/images/sources.png"><img src="docs/images/sources.png" width="195" alt="Book Sources" /></a><br /><sub>Sources</sub></td>
    <td align="center"><a href="docs/images/explore.png"><img src="docs/images/explore.png" width="195" alt="Explore" /></a><br /><sub>Explore</sub></td>
    <td align="center"><a href="docs/images/statistics.png"><img src="docs/images/statistics.png" width="195" alt="Reading Statistics" /></a><br /><sub>Statistics</sub></td>
  </tr>
</table>

</details>

## Installation

Requires **iOS / iPadOS 15.0 or later**. Builds run on GitHub Actions, so no Mac is required. The output is an **unsigned IPA** that you sign yourself.

### 1. Download and self-sign the unsigned IPA (recommended)

1. Open the [**Build unsigned IPA** workflow](../../actions/workflows/build-ipa.yml), choose the latest successful run, and download the `yuedu-h-unsigned-ipa-v0.1.0-build1` artifact from **Artifacts**. After a tagged release, you can also download the IPA and `SHA256SUMS` from [Releases](../../releases/latest).
2. Unzip the artifact and sign it with a tool you trust, such as SideStore / AltStore Classic, Sideloadly, Feather, ESign, or your usual signing service. Supported devices may also use [TrollStore](https://github.com/opa334/TrollStore).
3. Free Apple ID profiles usually expire after 7 days and must be re-signed. If iOS asks you to trust the developer, open **Settings → General → VPN & Device Management**.

> The workflow verifies the arm64 architecture, display name, bundle identifier, version, minimum OS, license resources, and unsigned state. Signing and installation use your own certificate and tooling; this project never asks for your Apple ID.

### 2. Build in the cloud with GitHub Actions

1. Fork this repository, or use your own copy, then open **Actions** and enable workflows if prompted.
2. Run **Build unsigned IPA → Run workflow** on `main`, then download the artifact.
3. Push a tag such as `v0.1.0` (matching the project version) to build and publish a GitHub Release with the IPA and `SHA256SUMS`. The release workflow then triggers the app-source updater.
4. For later versions, update `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Legado.xcodeproj/project.pbxproj`, commit, and push the matching `v<version>` tag.

### 3. SideStore / AltStore Classic source

After the first stable Release, `Update AltStore Source` generates `docs/altstore.json` and attaches `source.json` to that Release. Add the Release `source.json` URL or the raw `docs/altstore.json` URL under **Sources**. Do not add the old upstream source.

## What It Does

- **Legado Book Sources & Fast Search**: Import rules via JSON, files, URLs, QR codes, `legado://` links, or Legado share tokens (shibboleth). Supports concurrent multi-source search, result caching, source merging, batch testing, smart bookshelf filters, book notes, source switching on load failure, chapter comments, and custom login forms.
- **Local TXT & EPUB 2/3**: Custom chapter rules for TXT. EPUB 2/3 renders original typography, CSS, images, tables, and covers via Readium — with one-tap switching to plain text mode for TTS.
- **Reading, Highlights & Notes**: Traditional/Simplified Chinese conversion, custom local fonts, separate day/night background images, curl / cover / slide / scroll paging, volume-button, keyboard and Bluetooth gamepad paging, reading heatmap and timeline, plus adaptive layouts for iPad and dual-page reading. Long-press text to highlight in multiple colors, add notes, create cleanup rules directly, look up words, search in book, generate quote cards, and export bookmarks/notes as Markdown or JSON.
- **Text-to-Speech & Audiobooks**: Built-in iOS voices, 14 Microsoft Edge Chinese voices, downloadable **MeloTTS** offline Chinese voice (~75 MB, works offline with background chapter continuation), custom HTTP TTS, and **multi-voice narration** that assigns distinct voices to the narrator and characters. Audio book sources play directly with playback speed, intro/outro skip, LRC lyrics, and lock-screen background auto-advance.
- **Comics, Manga, Offline Cache & RSS**: Vertical webtoon scroll, left-to-right, and right-to-left manga layouts, auto-paging, hardware paging, offline chapter downloads with per-image retry (see [Comic Reader docs](docs/COMIC_READER.md)), plus built-in RSS reading.
- **Migration & Sync**: Import Android Legado backup ZIPs directly, back up and restore your full library (including local TXT/EPUB files), and sync reading progress for online text books via **WebDAV** or **iCloud Drive**. iCloud Documents builds use iCloud Drive/阅读H by default. If prompted, select the same private folder on each Apple device. Choose WebDAV for Android interoperability.
- **Reading preferences** can travel with a local or automatic backup. Opt in when creating the backup and again on the restore preview to transfer type size, spacing, headers, footers, colors, and day/night backgrounds. Both switches default to off. Backups with these settings need a compatible app version. Import custom font files separately.
- **Unread chapter counts** can be enabled in the bookshelf’s More menu. The count excludes the current chapter and stays hidden until the chapter total is known.

> Note on compatibility: Complex JavaScript, captcha, login, or WebView rules may still behave differently on iOS. Minimal reproducible test cases in Issues are always welcome.

## FAQ

**Why is the bookshelf empty after installing?**
阅读H ships with no built-in book sources. Import your own Legado-compatible sources under *Profile → Book Sources*, or import local TXT / EPUB files directly without any sources.

**Can I migrate from Android Legado?**
Yes. Export a backup ZIP from Android Legado and import it under *Profile → Other Settings → Import Legado Backup*, or configure WebDAV to sync reading progress for books on your shelf.

**Does offline TTS work in the background?**
Yes. Both system voices and the downloadable MeloTTS offline model synthesize audio on-device and continue automatically to the next chapter in the background.

## Source & Copyright Notice

阅读H only parses user-supplied rules and displays content fetched from third-party websites or local files. All copyrights belong to their respective authors and rights holders. Please use only authorized sources and support official releases.

## Contributing & License

- Bug reports and compatibility cases: [GitHub Issues](../../issues) (please remove personal accounts, cookies, and tokens before sharing logs or rules).
- Code and docs contributions: see [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
- Based on [Aminark/legado-ios](https://github.com/Aminark/legado-ios), licensed under **GNU GPL v3** ([LICENSE](LICENSE)). Upstream attribution and third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
