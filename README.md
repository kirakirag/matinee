# Matinee

Matinee is a native YouTube client for Mac, iPhone and iPad. It works without a YouTube account. Both apps use SwiftUI and yt-dlp. The Mac player uses libmpv and supports keyboard navigation throughout the app. The iPhone and iPad player uses AVPlayer.

It started as a replacement for FreeTube. FreeTube is an Electron app: opening a video took a visible moment, videos often failed to load, and it never looked like a Mac app. Matinee keeps only the parts of FreeTube that were in daily use and tries to do those well.

## Install

The Mac release requires Apple Silicon and macOS 27 or later. Run this command in Terminal.

```sh
curl -fsSL https://raw.githubusercontent.com/kirakirag/matinee/main/install.sh | sh
```

Quit Matinee before updating. The same command checks the release checksum and app signature before replacing `/Applications/Matinee.app`. Your subscriptions and history stay where they are.

The app is signed with a self-signed certificate rather than an Apple Developer ID, and it isn't notarized. That's fine with this command, because curl doesn't mark the download as quarantined. If you download `Matinee.zip` from the releases page with a browser instead, macOS blocks it until you allow it under System Settings → Privacy & Security.

For iPhone or iPad, [sign and install Matinee with your own Apple account](#building-for-ios). The release ZIP is for Mac.

## Bring your library over

- On the Mac, open Settings with ⌘,. Use **Import YouTube Subscriptions…** with the CSV from Google Takeout or FreeTube. Existing channels keep their names and avatars.
- Choose **Import YouTube History…** with your Google Takeout watch history in JSON format. These watches teach For You and stay separate from History.
- To bring both subscriptions and watch history over from FreeTube, quit both apps and use `matinee-import` on a copy of the FreeTube data folder. [AGENTS.md](AGENTS.md) has the export and import steps. These watches appear in History.

## Sync devices

On the same network or Tailscale, choose **Settings → Sync → Add Device** on both devices. Scan the displayed code with the iPhone or iPad, or enter the code manually. Pairing shares subscriptions, watch history and resume positions, dismissals and recent playlists. Downloads, settings and Takeout's separate recommendation history stay on each device.

For a one-time transfer, `matinee-import --export <copied-database> <output.matinee>` reads a database copy. Use SQLite's `.backup` command to include the latest writes. The exported file contains personal library data in plain JSON. Open it in Matinee on the other device, check the preview and choose **Merge**.

## What's in it

The window has a sidebar with one section per tab:

- Search: videos, channels and playlists, with FreeTube's filters for sort order, upload date, type and duration.
- Subscriptions: the newest videos from the channels you follow, newest first. The feed is built from each channel's public RSS feed, opens straight from a local cache and refreshes in the background.
- History: every video you played, with how far you got. A partly watched video resumes where you stopped.
- Playlists: YouTube playlists opened from a link or from a channel page. They play in order and advance on their own. Matinee doesn't make or edit playlists of its own.
- Downloads: videos and subtitles saved for offline viewing in `~/Movies/Matinee` on Mac and in the app on iOS. On Mac you can also save only the sound, as an `.m4a` file. Finished videos are removed after watching; saved sound stays. A storage limit removes the least recently used copies first, keeping the video playing and the one just saved.
- For You: recommendations ranked on your device (see below).
- Settings.

Channel pages are deliberately small: the latest videos, the channel's playlists, and a subscribe button.

Some other things Matinee does:

- SponsorBlock skips sponsor and self-promotion segments, and U undoes the last skip.
- DeArrow replaces clickbait titles and thumbnails with community ones. When DeArrow has no thumbnail, Matinee shows a frame from the middle of the video, never the uploader's designed thumbnail.
- With AirPods Pro, Max, or 3rd generation or later, head gestures can control the player: nod to play or pause, shake for the next video, hold a tilt to seek, faster the longer you hold it. After a SponsorBlock skip, a shake undoes it. Off by default; turning it on in Settings starts a one-minute setup in which Matinee learns how you make each gesture, and what your everyday movements look like, so it reacts to the first and not the second. It keeps learning afterwards: ⌘Z undoes a gesture you didn't mean and teaches Matinee to ignore that movement, and pressing the key yourself right after a gesture it missed teaches it that one. What it learns (a description of each movement, never the recorded motion) stays on your Mac, encrypted with a key in your keychain, and Settings can reset it. The tilt's hold rules come from [MousePods](https://github.com/starman-tech/mousepods) by Matteo Gaudioso.
- The player can show a video's top comments in a side panel. This is off by default and read-only.
- Some videos won't play without a YouTube account (age-restricted, members-only, or "confirm you're not a bot"). For those, the player says so and offers to open the video in Brave, in the browser profile you choose in Settings.

## Mac keyboard shortcuts

Key presses are handled in the window before they reach the menu bar, so holding an arrow key through a long list doesn't queue up lag. Shortcuts follow the physical key, so they also work with a non-Latin keyboard layout.

| Key | Action |
|---|---|
| ⌘1 to ⌘7, or Q W E R T Y | Switch section (the letters work when you're not typing) |
| ⌘, | Settings |
| ⌘F | Jump to the search field |
| ⌘K | Filter the current list |
| ⌘R | Refresh |
| ⌘P | Bring back the player |
| ⌘B | Show or hide the sidebar |
| ⌘V | Open a copied YouTube video, channel or playlist link |
| ⌘C | Copy the link of the selected item, or of the playing video |
| ⌘⌫ | Delete or unsubscribe (asks first) |
| ↑ ↓ or j k | Move through a list |
| Home End | First or last item |
| ↓ | From the search or filter field into the list |
| Return | Open |
| Escape | Go back to exactly where you were |

In lists, on the selected item:

| Key | Action |
|---|---|
| S | Save for offline |
| ⇧S | Save only the sound |
| D | Subscribe or unsubscribe |
| C | Open the channel |
| X | Not interested in this video (For You) |
| ⇧X | Not interested in this channel (For You) |
| ⌘Z | Undo the last dismissal (For You) or removal (History) |
| F | Reveal in Finder (Downloads) |
| Tab | Switch between Videos and Channels (Subscriptions) |
| ⌥1 to ⌥4 | Step through Sort, Date, Type and Duration (Search; with ⇧ to go back) |

In Settings, ↑ ↓ or j k move, ← → or h l change a value, Space or Return toggles or presses, and ⌫ on the models row deletes the downloaded models.

In the player:

| Key | Action |
|---|---|
| Space | Play or pause |
| ← → | Back or forward 5 seconds |
| J L | Back or forward 10 seconds |
| ↑ ↓, - = | Volume |
| , . | Slower or faster |
| F | Fullscreen |
| ⇧N | Next in the playlist, or the first "Up next" video when there's no playlist |
| ⇧P | Previous in the playlist |
| O | Comments and Up next panel (↑ ↓ to move, Return to open, Tab to switch tabs, Escape to close) |
| Q | Quality (↑ ↓ to choose, Return to apply, Escape to close) |
| V | Subtitles, the same way. Matinee remembers the language and turns it on for the next videos that have it |
| A | Audio language, for videos dubbed into other languages. Matinee remembers the choice |
| S | Save for offline |
| ⇧S | Save only the sound |
| D | Subscribe or unsubscribe |
| C | Open the channel |
| U | Undo the last SponsorBlock skip |
| Return | Open in Brave, when a video needs a signed-in account |
| Escape | Shrink to the mini player (leaving fullscreen) |
| ⌘W | Stop the video, also from the mini player |
| ⌘Z | Undo what the last head gesture did |

Leaving the player (Escape, C, another section) keeps the video playing in a corner while you browse. Click the mini player or press ⌘P to bring it back; its ✕ or ⌘W stops the video. With no video playing, ⌘W closes the window.

## Mac settings file

You can edit these preferences in `~/.config/matinee/settings.json`. Matinee rewrites the file when you change a preference in Settings and applies edits without a restart. A key you leave out keeps its value. Unknown keys and values of the wrong type are skipped, and Matinee tells you which. If the file isn't valid JSON, nothing changes until you fix it.

```json
{
  "audioLanguage" : "",
  "braveProfile" : "",
  "dearrowThumbnails" : true,
  "dearrowTitles" : true,
  "defaultQuality" : 0,
  "downloadLimitGB" : 0,
  "headGestures" : false,
  "localModels" : true,
  "openglPlayback" : false,
  "recommendations" : true,
  "showComments" : false,
  "sponsorblock" : {
    "filler" : false,
    "interaction" : false,
    "intro" : false,
    "music_offtopic" : false,
    "outro" : false,
    "preview" : false,
    "selfpromo" : true,
    "sponsor" : true
  },
  "subtitleLanguage" : ""
}
```

`defaultQuality` is the highest resolution to play: 2160, 1440, 1080, 720 or 480, or 0 for the best available. `braveProfile` is the Brave profile folder name, such as `Profile 1`; empty means the default profile. `subtitleLanguage` and `audioLanguage` are language codes such as `en` or `pt-BR`, set by the player's V and A menus. An empty `subtitleLanguage` means subtitles are off; an empty `audioLanguage` plays each video in its original language.

`downloadLimitGB` accepts 5, 16 or 32 GB, or 0 for no limit. The limit uses decimal gigabytes.

## Recommendations without an account

Matinee builds recommendations on your device.

Up next is the list of suggestions from the watch page of the video you're playing. For You collects the suggestions next to your last 20 watches and ranks them by how much each one resembles what you actually watched. Videos and channels you mark "not interested" drop out, and similar ones move down.

On Mac, Local AI ranking is on by default. Matinee downloads two models from Hugging Face once and runs them on the Mac's GPU through [MLX](https://github.com/ml-explore/mlx-swift).

- [multilingual-e5-large](https://huggingface.co/intfloat/multilingual-e5-large) (2.2 GB, MIT) embeds each video's title and description.
- [JevK5](https://huggingface.co/alibiserikbay/JevK5) (8 GB, Apache-2.0), a fine-tune of Qwen3.5-4B, reads a short profile of your subscriptions, recent watches and dismissals, then reorders the top 40.

The list appears right away and is refined in the background. When something has changed, Matinee re-ranks after the Mac has sat untouched for 10 minutes and nothing is playing, and it stops the moment you come back. Closing the window doesn't quit the app, so this keeps working with the window closed.

On iPhone and iPad, Local AI ranking is opt-in. The smaller models use about 2.9 GB. Downloads wait for Wi-Fi unless you allow cellular data. Refinement waits during playback and can be skipped for low power, memory or temperature. The simulator skips local AI.

YouTube only sees which watch pages Matinee loads. It never sees an account, cookies, or the ranking.

`Scripts/recommendations/` has the offline experiments that picked these models and weights.

## How it works

The app and everything it starts run in the macOS App Sandbox. It can reach the network, read and write `~/Movies` and `~/.config/matinee`, and read a file you pick yourself (the Takeout imports). Nothing else outside its container.

- `Matinee/Matinee` and `Matinee/MatineeiOS` hold the platform-specific views and players. `Matinee/SharedUI` contains shared screen models and download controllers. `Matinee/SharedAI` contains the local model runtime and text caching.
- `Matinee/MatineeKit` holds the SQLite store, feed, search, ranking, sync, worker protocol, SponsorBlock and DeArrow.
- `Matinee/Worker/matinee_worker.py` is a long-running yt-dlp process that the app talks to over stdin and stdout in JSON lines. It resolves streams, searches, lists channels and playlists, and downloads. It runs on a bundled Python, with a URL allowlist, and nothing derived from network data ever picks a program to run.
- On Mac, yt-dlp uses Deno. On iOS, `Matinee/Worker/ios_worker.py` runs with embedded CPython, and background URLSession transfers and AVFoundation handle downloads.
- libmpv runs inside the app and draws into the app's own view. `Scripts/mpv/` has the two patches that make that work.
- No web view renders anything from the network.

## Building

You need an Apple Silicon Mac with macOS 27 and Xcode 27. Add Xcode's Metal toolchain once with `xcodebuild -downloadComponent MetalToolchain`. The Mac build uses a patched libmpv, Homebrew libraries and FFmpeg. The scripts list missing dependencies.

```sh
Scripts/fetch_runtime.sh          # Python, yt-dlp and Deno, checked against pinned hashes
Scripts/build_mpv.sh              # libmpv with Matinee's patches, into Mpv.bundle
Scripts/bundle_ffmpeg.sh          # ffmpeg, which yt-dlp uses to merge downloads
Scripts/make_signing_identity.sh  # once: a stable local code-signing identity
Scripts/install_app.sh            # Release build, signed, installed to /Applications
```

For development, run the first three scripts, open `Matinee/Matinee.xcodeproj` and run the `Matinee` scheme. The last two scripts are for a signed local installation.

`Scripts/install_app.sh --check` builds an ad hoc signed release and verifies the app and its helpers without installing it. It warns if a library targets a newer macOS than the app.

If Homebrew shipped a newer build of dav1d, HarfBuzz, Little CMS, libunibreak or SVT-AV1, run `Scripts/build_mpv.sh --compat` followed by `Scripts/bundle_ffmpeg.sh`. This option needs CMake. It rebuilds only the affected libraries for macOS 27.0 using the installed Homebrew recipes’ source archives and checksums. Homebrew’s copies stay in place. Run `--check` again and test playback on the oldest supported Mac before distributing a release.

### Building for iOS

Use an Apple Silicon Mac with Xcode 27, its Metal toolchain (see [Building](#building)), and an iPhone or iPad running iOS or iPadOS 27. The Mac app, mpv and Homebrew are optional.

1. In **Xcode → Settings → Apple Accounts**, sign in with your Apple account. A free Personal Team works. Select your team and use **Manage Certificates → + → Apple Development** if you need a signing certificate.
2. Connect and unlock your device. Trust this Mac and pair the device in Xcode. Enable **Settings → Privacy & Security → Developer Mode** on the device and follow the restart prompts. See [Apple’s device setup guide](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices).
3. From a Terminal window on your Mac, run the following for a new checkout.

```sh
git clone https://github.com/kirakirag/matinee.git
cd matinee
Scripts/install_ios.py
```

The script selects the connected device and signing team when each is unambiguous. Xcode can register the device and create a provisioning profile with Apple. The script prepares Python, builds the Release app, checks the signature and profile, and installs it in place. Once set up, you can run it from Terminal with the project closed.

- If you have several devices or teams, pass `--device "My iPhone"` or `--team TEAM_ID`. Run `xcrun devicectl list devices` to find your device.
- To update an existing build, use the same team and bundle ID every time. Pass `--bundle-id com.example.matinee` with your existing ID if you previously installed through Xcode. Otherwise the script chooses a stable ID for your team.
- To check signing without installing, add `--build-only`. To use only existing signing assets, add `--no-provisioning-updates`.
- For updates, run `git pull --ff-only` in the checkout and rerun the same installer command. [Personal Team profiles expire after seven days](https://developer.apple.com/help/account/basics/about-your-developer-account). Rerun the installer with automatic signing to renew.

#### Using an existing certificate

If you have your own `.p12`, [import it into Keychain Access](https://developer.apple.com/documentation/xcode/sharing-your-teams-signing-certificates). An iPhone requires an Apple-issued identity with its private key and a [provisioning profile](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile) that covers the app, certificate and device. Install your manual development profile in Xcode. Replace the example values below with your own.

```sh
Scripts/install_ios.py --team TEAM_ID --bundle-id com.example.matinee \
  --profile "My development profile" --identity "Apple Development"
```

`--profile` accepts the installed manual profile’s name or UUID. `--identity` accepts a Keychain identity or its fingerprint from `security find-identity -v -p codesigning`. For an Xcode-managed profile, omit both options and use automatic signing. Keep certificates, passwords, profiles and signed iOS builds out of the repository. The script uses Keychain and leaves the project’s signing settings unchanged.

#### Using Xcode directly

Run `Scripts/fetch_runtime_ios.sh` from the project root. It verifies the Python archives and wheels and prepares `Matinee/iOSRuntime`. Open `Matinee/Matinee.xcodeproj`, choose `MatineeiOS` and run on an iOS 27 simulator. For a physical device, choose your team under **Signing & Capabilities** and set `MATINEE_IOS_BUNDLE_ID` in **Build Settings** to a unique ID for your team.

### Tests

Both app schemes run `MatineeKitTests` with ⌘U. The `MatineeKit` scheme can run core tests without bundling an app. From the project root, choose an installed simulator from `xcrun simctl list devices available` and substitute its name below.

```sh
xcodebuild -project Matinee/Matinee.xcodeproj -scheme MatineeKit -destination 'platform=macOS' test
xcodebuild -project Matinee/Matinee.xcodeproj -scheme MatineeiOS -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
python3 -I Matinee/Worker/test_matinee_worker.py
python3 -m unittest discover -s Scripts -p 'test_install_ios.py'
```

The Mac suite checks that the worker in `Runtime.bundle` matches `Matinee/Worker/matinee_worker.py`. Run `Scripts/fetch_runtime.sh` once and refresh the copy when editing that script. The worker subprocess tests run on Mac. Pipe-based worker tests run on both platforms. Tests requiring Apple's on-device title model skip when the model cannot load.

## Credits

Matinee depends on [yt-dlp](https://github.com/yt-dlp/yt-dlp), [mpv](https://mpv.io), [FFmpeg](https://ffmpeg.org), [Deno](https://deno.com), [MLX Swift](https://github.com/ml-explore/mlx-swift-lm) and [swift-transformers](https://github.com/huggingface/swift-transformers), and on data from [SponsorBlock](https://sponsor.ajay.app) and [DeArrow](https://dearrow.ajay.app). [FreeTube](https://freetubeapp.io) showed what a private YouTube client could be.

Matinee is not affiliated with YouTube or Google.

## License

Matinee is free software under the GNU General Public License, version 3 or later. See `LICENSE`.

Release builds bundle mpv, FFmpeg and other libraries under their own licenses; `THIRD_PARTY_NOTICES.md` lists them. FFmpeg in those builds is built with GPL components, which is why Matinee is under the GPL. Each release's `Matinee-sources.tar` holds the source of every GPL and LGPL library in it.
