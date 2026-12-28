# MicPause

Pauses your music while you talk to Claude, and brings it back when you stop. It works on a single Mac, or across two: music on one, Claude on the other.

<img src="screenshot.png" width="393" alt="The MicPause menu in the menu bar">

Every time I started dictating to Claude I had to pause the music first. MicPause does that for me, with a short fade out and back in.

Especially recommended if, like me, you work with Bad Bunny at a volume the neighbours can dance to. Claude's microphone does not need to hear the whole of *Tití Me Preguntó* before every prompt.

## How it works

- **MicPause.app** runs in the menu bar of the Mac that plays the music. It watches which apps on that Mac are using the microphone. When Claude starts using it, MicPause pauses whatever is playing; when Claude lets go, it resumes. A switch in its menu turns it on and off.
- **micwatch** is optional, for a second Mac. It runs in the background on a laptop you talk to Claude on, watches the microphone there in the same way, and tells MicPause on the music laptop over the local network.

Nothing listens to audio. Both pieces only ask macOS which apps have the microphone open.

What gets paused:

- **Spotify**, through its own scripting commands, fading its volume.
- **Anything playing in a browser** (YouTube and the like), through the same pause command the keyboard's play/pause key sends, fading the Mac's output volume around it.

MicPause only resumes what it paused itself. If nothing was playing, nothing starts.

It also keeps Spotify out of the way of videos: when a browser on the same Mac starts playing sound, Spotify fades out and stays paused until you start it again. "Pause Spotify while a video plays" in the menu turns this off.

Calls work the same way: when Slack, Zoom, Teams, FaceTime, Webex or a browser (Google Meet) holds the microphone for more than a second, on either laptop, Spotify fades out and stays paused. Discord is left alone. "Pause Spotify when a call starts" in the menu turns this off.

## Setup

**On the Mac that plays the music**, with Xcode Command Line Tools installed:

```bash
./install.sh
```

This builds the app, puts it in `~/Applications`, starts it at login and launches it. The first time it pauses Spotify, macOS asks whether MicPause may control Spotify; allow it.

That is all a single Mac needs.

**On a second laptop** (optional, same network), click the MicPause menu bar icon on the music laptop, choose "Copy setup command for the other laptop", and run that command in Terminal there. It downloads micwatch from the music laptop and installs it as a background service. macOS may ask to let micwatch find devices on the local network; allow it.

By default micwatch reacts to apps whose bundle id or path contains `anthropic` or `claude`. To react to something else, set `MICPAUSE_MATCH` when running the setup command, for example `MICPAUSE_MATCH=any` for every app that uses the microphone.

## Removing it

- Music Mac: `./uninstall.sh`
- Second laptop: `~/Library/Application\ Support/MicPause/uninstall.sh`

## Limits

- Built and tested on macOS 27 on Apple silicon. Per-app microphone detection needs macOS 14.2 or later.
- The browser pause uses MediaRemote, a private macOS framework. Apple could change or block it in any update.
- The browser pause goes to whichever app macOS treats as the current player, so with two browser tabs playing only one stops.
- The two laptops talk over plain HTTP on the local network, guarded by a random token in the URL. It can pause and resume music and nothing else.

## Troubleshooting

On the second laptop, `~/Library/Application Support/MicPause/watcher.log` shows every app that starts or stops using the microphone and whether it matched. `micwatch --list` prints every app macOS knows about and which ones have the microphone open.
