<div align="center">
  <h1>TemperPlayer</h1>
  <p>A native macOS library player and audio-analysis workspace built with SwiftUI and Zig.</p>
  <p>
    <img src="https://img.shields.io/badge/platform-macOS%2014%2B-blue?logo=apple" alt="macOS 14 or newer">
    <img src="https://img.shields.io/badge/UI-SwiftUI-orange?logo=swift" alt="SwiftUI">
    <img src="https://img.shields.io/badge/DSP-Zig-yellow?logo=zig" alt="Zig DSP core">
    <img src="https://img.shields.io/badge/release-v0.3.0-blueviolet" alt="v0.3.0">
  </p>
  <img width="1280" height="720" alt="TemperPlayer library and visualization workspace" src="https://github.com/user-attachments/assets/21460c7f-2bb7-4c37-8a1f-e367e1821284" />
</div>

## What it does

TemperPlayer is a local music player for macOS with the meters of a mastering studio.

- **Meters** — spectrum, sharpened spectrogram, waveform, stereo, oscilloscope and loudness, in step with what you hear. Loudness and true peak follow ITU-R BS.1770 and EBU Tech 3341/3342.
- **Pitch control** — ±12 semitones without changing speed. At 0 the file plays untouched.
- **Playback** — gapless, follows output changes, and optionally up to 200% volume with a limiter.
- **Local library** — FLAC, WAV, MP3, M4A, AAC and MP4 in mono or stereo. Search, sort, playlists, a queue, and batch editing.
- **Your files stay yours** — they are referenced in place and never changed or deleted.
- **Fits anywhere** — from a small player or the menu bar up to a full window of meters.

## Using the app

Start with **Import** (⌘O), or drop audio files and folders into the window. Double-click a track to play it. Drag the line above the meters to resize them; right-click them for options.

See the [user guide](docs/user-guide.md) for deletion semantics, playlists, metadata, shortcuts, and backups.

## Download

Download `TemperPlayer-v0.3.0.dmg` and `SHA256SUMS` from the [v0.3.0 release](https://github.com/achuthanmukundan00/temper-player/releases/tag/v0.3.0). Verify with `shasum -a 256 -c SHA256SUMS`, then drag the app to Applications.

The download targets **Apple silicon** and requires **macOS 14 or newer**. It is **ad-hoc signed, not Developer ID signed or notarized**. macOS may block its first launch; only if you trust the download, approve it in **System Settings → Privacy & Security → Open Anyway**. Do not disable Gatekeeper globally. Back up `~/.temperplayer` before upgrading; replacing the app leaves your library and original audio files in place.

## Build from source

Prerequisites:

- macOS 14+
- Xcode 15.3+
- Zig 0.16.0

```bash
git clone https://github.com/achuthanmukundan00/temper-player.git
cd temper-player

cd zig-core
zig build -Dtarget=native --release=fast

cd ../TemperPlayer
swift build -c release
```

`Package.swift` links the Swift target against `zig-core/zig-out/lib/libtemperplayer.dylib`, so build the Zig library first. Use Zig **0.16.0** (not 0.14.x). Source builds resolve the dynamic library automatically; packaged apps should bundle it under `Contents/Frameworks`.

```bash
cd TemperPlayer  # from the repository root
swift test
swift run -c release
```

Tests use temporary databases and generated audio fixtures, not your music library. To manually try the UI with a separate empty library:

```bash
TEMPERPLAYER_LIBRARY_DIRECTORY="$(mktemp -d)" swift run -c release
```

The signal processing has its own tests, which include the EBU loudness cases:

```bash
(cd zig-core && zig build test -Dtarget=native --summary all)
```

A macOS CI workflow builds the native Zig core, runs the Zig and Swift tests, and validates release packaging. To build a native-architecture DMG locally:

```bash
./scripts/package-macos.sh /tmp/temperplayer-package
```

Use a fresh output directory. The script embeds the matching Zig dylib, removes source-only library paths, ad-hoc signs the bundle, and writes the DMG plus `SHA256SUMS`. Version metadata lives in `packaging/Info.plist`. The [release checklist](docs/release-checklist.md) covers signing/notarization and remaining manual validation gates.

## Architecture

```text
file → decoder → pitch → stream ring ─┬→ limiter and volume → output device
                                      └→ meters (read at the audible sample)
```

| Part | Contents |
| --- | --- |
| `TemperPlayer/Sources/TemperPlayer/Audio` | Engine, output device, queue logic |
| `TemperPlayer/Sources/TemperPlayer/Meters` | Metal drawing |
| `TemperPlayer/Sources/TemperPlayer/Library` | SQLite, import, tags, covers, background analysis |
| `TemperPlayer/Sources/TemperPlayer/UI` | SwiftUI views |
| `zig-core/src` | Stream, pitch shifter, limiter, loudness, spectrum, file scan |

Zig does everything that touches samples, including the audio callback, which takes no locks and allocates nothing. Swift decodes files with macOS's own decoders and owns the library and interface. [`temperplayer.h`](TemperPlayer/Sources/CTemperPlayer/include/temperplayer.h) documents the boundary. The reasoning is in the [design](docs/superpowers/specs/).

## Project status

v0.3.0 is the latest packaged release. See [CHANGELOG.md](CHANGELOG.md) for changes and [release notes](docs/releases/v0.3.0.md) for validation and limitations.
