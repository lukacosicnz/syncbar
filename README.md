# SyncBar

Keeps folders on your Mac in sync with your own server, right from the menu bar. SyncBar is a native Mac app for
[Syncthing](https://syncthing.net): it installs it, sets up the server, shows what's going on, and says what to do when
something is wrong.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/desktop-light.png">
  <img src="docs/desktop-dark.png" width="900" alt="The menu bar icon with its panel, showing progress, speed, servers, folders and recent changes. Next to it the settings, with a chart of the daily traffic.">
</picture>

- **At a glance:** whether everything is in sync, how much is left, how long that takes, and how fast it's going.
- **In control:** pause (for an hour, until tomorrow, on battery, on a hotspot), stop and start, speed limits, a slow
  mode with a schedule.
- **Your servers' health:** CPU, memory and, if it's a laptop, the battery of every server.
- **Folders your way:** direction, ignored files, old versions, and which server gets what.
- **Several servers**, which also keep each other up to date while the Mac sleeps. One that isn't yours alone only gets
  encrypted copies.
- **When things go wrong:** plain words and a button that helps, for a full disk, a missing drive, blocked access, a file
  that was changed in two places, and many more.

## What it looks like

The panel changes with what's going on: everything in sync, something to take care of, or a server that can't be reached.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/states-light.png">
  <img src="docs/states-dark.png" width="900" alt="Three panels: up to date, two things that need attention with buttons to solve them, and a server that is offline">
</picture>

The activity window lists what's still to come, file by file and server by server, what went wrong, and files that were changed in two places at once.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/activity-light.png">
  <img src="docs/activity-dark.png" width="900" alt="Activity: the files being transferred right now with their progress, and the ones that follow">
</picture>

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/conflicts-light.png">
  <img src="docs/conflicts-dark.png" width="900" alt="Activity: two versions of a file that was changed on both sides, with buttons to keep one of them">
</picture>

An assistant takes care of the setup, on the Mac and on the server.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/setup-light.png">
  <img src="docs/setup-dark.png" width="900" alt="The setup assistant while it sets up a server: signed in, Syncthing installed, configured and started, now pairing it with this Mac">
</picture>

<sub>All pictures show the app's own demo data.</sub>

## Getting started

You need macOS 26 or later, Xcode 27 to build the app, and a server you can log in to with SSH. Any device that already
runs Syncthing works as well.

```bash
Scripts/build.sh install
```

This builds SyncBar, puts it into /Applications and opens it. Then there are three steps:

1. **Install Syncthing.** SyncBar downloads it from the Syncthing project and checks the developer's signature. If you
   already use Syncthing, from Homebrew for example, SyncBar works with the copy that's there.
2. **Connect your server.** Enter what you'd type after `ssh`. SyncBar signs in with your SSH keys and settings, or asks
   for the password, and sets up Syncthing for that user. It doesn't need administrator rights.
3. **Choose a folder.** It's copied to the server, and from then on changes on either side reach the other.

macOS asks a few things along the way:

| Question | Why |
| --- | --- |
| A background item from “Kastelo AB” was added | That's Syncthing. Kastelo is the company that signs it. |
| “syncthing” wants to find devices on your local network | Only matters if a server is on the same network as the Mac. |
| Access to Documents, Desktop, iCloud Drive or an external disk | Syncthing is a program of its own and needs its own permission. SyncBar shows how to give it. |
| Notifications | SyncBar can tell you when something needs attention. You choose what in Settings. |

## Two programs, on purpose

Syncthing does the syncing. It runs by itself, started by macOS when you log in. SyncBar only watches and controls it.

| When you… | …syncing |
| --- | --- |
| quit SyncBar, update it, or it crashes | goes on |
| click Pause | waits, on this Mac, until you resume it or the time is up |
| stop Syncthing in Settings › Syncthing | is off until you start it again, even after a restart |

A few things are SyncBar's work and need it to be running: notifications, slow mode by schedule, pausing on battery or on
a hotspot, and resuming when a pause is over. So before it quits, SyncBar takes back a pause it started by itself, and
asks about one that would end later.

## Servers

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/servers-light.png">
  <img src="docs/servers-dark.png" width="900" alt="Settings: two servers, one of which only stores encrypted copies, and a button that connects them with each other">
</picture>

**Set up over SSH.** SyncBar runs one script on the server. It installs Syncthing for your user in `~/.local/bin` (for
root in `/usr/local/bin`), makes it start with the server, and makes it accept this Mac. A Syncthing that's already there
is used the way it is. Folders go to `~/Sync`, or wherever you like. Linux servers and Macs both work.

**Already runs Syncthing.** Exchange the two device IDs instead. Settings › Servers shows this Mac's, also as a QR code.
With an SSH login, which you enter on the server's page, SyncBar can approve this Mac there for you. It also shows such a
server's CPU, memory and battery. It only reads them while its panel or that page is open, and installs nothing for that.

**More than one.** Pick the servers for each folder. Under Settings › Servers › Between servers you can connect them with
each other, so a change on one reaches the other without the Mac.

**Set up again.** If a server still has the folders from an earlier setup, SyncBar continues with them instead of sending
everything again. Folders that are only on the server are listed on its page and can be added to the Mac.

### A server that isn't yours alone

Turn on “Only store encrypted copies” for a rented or shared server. Files are then encrypted on the Mac before they
leave it. The server sees neither their contents nor their names, only the name of the folder, roughly how much there is,
and when something changes.

- It takes a password to read such a copy. SyncBar makes one up and uses it for all your folders, unless you choose your
  own for one of them, and shows it on each folder's page. **Keep a copy somewhere else:** without it, nobody can read
  what's on that server, you included.
- Syncthing [calls this feature beta](https://docs.syncthing.net/users/untrusted). Don't make it the only copy.
- If a file is changed in two places at once, an encrypted server can hold on to the older version for good. SyncBar
  notices that and offers “Send Again”.

To read such a copy without the Mac, use Syncthing on any computer that has the files:

```bash
syncthing decrypt --to ~/Restored --password 'the folder’s password' ~/Sync/Documents
```

## Where things are

| On this Mac | |
| --- | --- |
| Syncthing itself | `~/Library/Application Support/SyncBar/Engine/syncthing` |
| Its settings, identity and index | `~/Library/Application Support/Syncthing` |
| What starts it | `~/Library/LaunchAgents/com.lukacosic.syncbar.syncthing.plist` |
| Its log | `~/Library/Logs/SyncBar/syncthing.log` |
| SyncBar's own memory: daily traffic, recent changes | `~/Library/Application Support/SyncBar` |

On a server, SyncBar keeps a list of everything it added in `~/.local/state/syncbar`. Whatever isn't on it stays when you
remove the server.

## Removing it

1. Settings › Servers › your server › **Remove Server…**, and choose “Remove and Uninstall There”. The files stay on both
   sides.
2. Settings › Syncthing › **Remove Syncthing from this Mac**. Its settings and this Mac's device ID are kept, so you can
   come back later. To forget them too, delete the two folders in `~/Library/Application Support` from the table above.
3. Quit SyncBar and move it to the Trash.

## Limits

- The build is signed for this Mac only. To give the app to others, set `CODE_SIGN_IDENTITY` to a Developer ID certificate
  and have the app notarized by Apple. Without a certificate macOS may also turn down notifications without asking.
- Setting up a server has been tried for real on Ubuntu, with an SSH key. Other Linux systems, a Mac as the server and
  logging in with a password are only covered by simulated tests so far.
- Syncthing is not a backup: what you delete on one side is deleted on the other. Old versions can be kept per folder.
- If you connect SyncBar to a Syncthing that you look after yourself, its API key is stored in SyncBar's preferences,
  readable by your user account only. That's how Syncthing keeps it, too.

## Working on it

```
App/                   the app target: an entry point, the icon, Info.plist
Packages/SyncBarKit/
  SyncthingKit         client for Syncthing's REST API and event stream
  EngineKit            installs, checks and looks after Syncthing on this Mac, through launchd
  ServerSetup          sets up and removes Syncthing on a server, over ssh
  SyncCore             the model: status, time left, problems, the live session
  SyncBarUI            everything you see
  SyncBarDemo          a tool for tests and pictures, not part of the app
```

The app shows pretend data with `--demo`, without touching anything. The scenarios are in `DemoScenario.swift`.

```bash
build/SyncBar.app/Contents/MacOS/SyncBar --demo syncing
```

With `--profile` it uses a Syncthing, settings and launch agent of its own, next to the real ones.

```bash
build/SyncBar.app/Contents/MacOS/SyncBar --profile test
```

Tests run in `Packages/SyncBarKit`. The integration tests start real Syncthing processes that talk to each other, on this
Mac only, and are skipped unless you name the program to use.

```bash
SYNCBAR_TEST_SYNCTHING="$HOME/Library/Application Support/SyncBar/Engine/syncthing" swift test
```

`SyncBarDemo` photographs every screen, or runs the app and works through a list of steps the way VoiceOver would.

```bash
swift run SyncBarDemo shoot --out ~/Desktop/shots --only panel/syncing,settings/servers@mesh
```

It also measures how busy a window keeps the processor while nobody does anything. That should be one or two percent, even
in the middle of a big sync. Only the setup assistant takes more, because its background moves.

```bash
swift run -c release -Xswiftc -enable-testing SyncBarDemo cost --only panel/syncing,activity/remaining
```

## License

SyncBar is under the [MIT license](LICENSE). Syncthing is a separate program with its own license, the
[Mozilla Public License 2.0](https://github.com/syncthing/syncthing/blob/main/LICENSE).
