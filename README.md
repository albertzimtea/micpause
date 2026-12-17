# MicPause

Pauses the music on one Mac while you talk to Claude on another, and brings it back when you stop.

I work on two laptops: one plays music, the other is where I dictate to Claude. Every time I started talking I had to reach over and pause the music. MicPause does that for me, with a short fade out and back in.

## How it works

There are two small pieces:

- **MicPause.app** runs in the menu bar of the music laptop. It waits for a signal on the local network and pauses or resumes whatever is playing. A switch in its menu turns it on and off.
- **micwatch** runs in the background on the laptop you talk to Claude on. It watches which apps are using the microphone. When Claude starts using it, micwatch tells the music laptop to pause; when Claude lets go, to resume.

Nothing listens to audio. micwatch only asks macOS which apps have the microphone open.

What gets paused:

- **Spotify**, through its own scripting commands, fading its volume.
- **Anything playing in a browser** (YouTube and the like), through the same pause command the keyboard's play/pause key sends, fading the Mac's output volume around it.

MicPause only resumes what it paused itself. If nothing was playing, nothing starts.

## Setup

Both Macs need to be on the same network.

**On the music laptop**, with Xcode Command Line Tools installed:

```bash
./install.sh
```

This builds the app, puts it in `~/Applications`, starts it at login and launches it. The first time it pauses Spotify, macOS asks whether MicPause may control Spotify; allow it.

**On the other laptop**, click the MicPause menu bar icon on the music laptop, choose "Copy setup command for the other laptop", and run that command in Terminal there. It downloads micwatch from the music laptop and installs it as a background service. macOS may ask to let micwatch find devices on the local network; allow it.

By default micwatch reacts to apps whose bundle id or path contains `anthropic` or `claude`. To react to something else, set `MICPAUSE_MATCH` when running the setup command, for example `MICPAUSE_MATCH=any` for every app that uses the microphone.

## Removing it

- Music laptop: `./uninstall.sh`
- Other laptop: `~/Library/Application\ Support/MicPause/uninstall.sh`

## Limits

- Built and tested on macOS 27 on Apple silicon. Per-app microphone detection needs macOS 14.2 or later.
- The browser pause uses MediaRemote, a private macOS framework. Apple could change or block it in any update.
- The browser pause goes to whichever app macOS treats as the current player, so with two browser tabs playing only one stops.
- The two laptops talk over plain HTTP on the local network, guarded by a random token in the URL. It can pause and resume music and nothing else.

## Troubleshooting

On the other laptop, `~/Library/Application Support/MicPause/watcher.log` shows every app that starts or stops using the microphone and whether it matched. `micwatch --list` prints every app macOS knows about and which ones have the microphone open.
