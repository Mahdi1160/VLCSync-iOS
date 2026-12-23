# VLCSync-iOS

A small [Syncplay](https://github.com/syncplay/syncplay) client for [VLC on iOS](https://github.com/videolan/vlc-ios). It is a dylib injected into [VLC](https://github.com/videolan/vlc), so you can watch in sync with friends who use Syncplay on a computer. No jailbreak is required.

## Features

- Two-way play, pause and seek synchronisation
- TLS (required by default) and server passwords
- In-app chat with an unread indicator, including right-to-left text
- Ready state of each user, and a warning when file name, duration or size differ
- Manual time offset to compensate for a device that lags
- Saved servers
- Floating buttons: ⚙️ settings and 💬 chat

Not supported: shared playlists and operator passwords for managed rooms.

## Compatibility

| | |
|---|---|
| iOS | 15.0 or later (build target) |
| Architecture | arm64 |
| VLC | Written for the 3.7 series |
| Tested on | iPhone 7 Plus, iOS 15.8.8, TrollFools |

Features added in the latest version may not have been tested on a device yet. Reports are welcome.

## Installation

1. Download `VLCSync-x.y.z.dylib` from the Releases page, or build it yourself.
2. In [TrollFools](https://github.com/Lessica/TrollFools), select VLC and inject the dylib.
3. Force-close VLC and open it again.

**Updating:** eject the old dylib first. File names include the version, so otherwise both copies stay loaded.

## Usage

1. Tap ⚙️ and enter the server, room and your name.
2. Tap **Start**, then play a video. Everyone needs their own copy of the same video.

Button colour: grey = stopped, orange = connecting or waiting for a video, green = in sync.
A yellow dot means someone's file differs from yours. A red dot means a new chat message.

**Time offset:** a positive value keeps this device further ahead of the room.

## Limitations

- Like Syncplay, small differences (about 1.5 seconds or less) are not corrected automatically.
- In normal rooms a device that is behind is not fast-forwarded; the one ahead slows down or rewinds.
- A newly opened video jumps to the room's current position.

## Privacy and safety

- Nothing connects until you tap **Start**, and only to the server you enter.
- Your name, chat messages and the video's file name, size and duration are sent to the server and visible to the room. The file path is not sent.
- Passwords are saved as MD5 hashes (what the protocol sends) in VLC's preferences. This is weak protection: do not reuse an important password.
- Injection modifies the app; use at your own risk.

## Building on Linux

Verified on x86_64 Ubuntu 24.04.

```sh
sudo apt update
sudo apt install -y build-essential git curl perl rsync fakeroot xz-utils libxml2

export THEOS="$HOME/theos"
git clone --recursive https://github.com/theos/theos.git "$THEOS"

# iOS toolchain
curl -L https://github.com/L1ghtmann/llvm-project/releases/latest/download/iOSToolchain-x86_64.tar.xz \
  | tar -xJf - -C "$THEOS/toolchain/"

# iOS 15.6 SDK
git clone --depth 1 --filter=blob:none --sparse https://github.com/theos/sdks /tmp/sdks
git -C /tmp/sdks sparse-checkout set iPhoneOS15.6.sdk
cp -a /tmp/sdks/iPhoneOS15.6.sdk "$THEOS/sdks/"

# in the project directory
make clean && make
```

The result is `VLCSync-<version>.dylib` in the project directory.

## License

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE).
