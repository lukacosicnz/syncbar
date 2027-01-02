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
  <img src="docs/conflicts-dark.png" width="780" alt="Activity groups Git conflicts by repository and offers Keep Both for ordinary files">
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

Syncthing syncs your files. It runs by itself, started by macOS when you log in. SyncBar watches and controls it.

| When you… | …syncing |
| --- | --- |
| quit SyncBar, update it, or it crashes | goes on |
| click Pause | waits, on this Mac, until you resume it or the time is up |
| stop Syncthing in Settings › Syncthing | is off until you start it again, even after a restart |

Git Handoff, notifications, scheduled slow mode, automatic pauses and timed resumes need SyncBar running.
Before quitting, SyncBar takes back a pause it started by itself and asks about one that would end later.

## Reviewing conflicts

Open **Activity › Conflicts**. The current file has the usual name. The conflict copy holds a different version.
Open each one to compare them. A later timestamp alone can't tell you which changes matter.

- **Keep Both** gives the copy a new name with a `.saved-` suffix and keeps it next to the current file.
- **Trash Conflict Copy** leaves the current file in place. **Replace Current File** puts the copy in its place.
  The displaced file goes to this Mac's Trash. [Syncthing can propagate the change](https://docs.syncthing.net/users/syncing.html#conflicting-changes)
  to other devices. Their Trash may have no copy.
- **Restore Original Name** appears when only the conflict copy is available here. Check the other devices first.
  Restoring can bring back a file you meant to delete.

## Git Handoff

Continue on your other device without committing or pushing. Work on one device at a time.
**If Activity shows Git conflicts, [recover both copies](#recovering-existing-git-conflicts) before setup.**

Save your work, stop agents and let file sync finish. In **Settings › Folders**, select the shared
folder and open **Git Handoff**.

- **Automatically add repositories** excludes every `.git` in this share from Syncthing on both devices,
  including skipped and future repositories. Existing Git data stays on disk. SyncBar checks for
  repositories on both devices at setup and about every five minutes.
- **Create missing checkouts** lets you start a repository on either device, even before your first
  commit. New automatic setups include this option. If automatic setup was already on before the
  update, turn this option on separately. Turn it off to enroll only repositories that already match.
- **Add Repository…** or **+** enables a single checkout. Manual setup adds a scoped exclusion such as
  `/apps/site/.git` on both devices if needed. Other projects keep their existing rules.
- **Automatically merge independent commits** is on by default for existing and new repositories.
  Expand a repository to turn off [automatic merges](#automatic-merges) for that checkout.
- Turning off automatic setup stops discovery. Enrolled repositories keep using Git Handoff. Expand a row
  and choose **Turn Off…** to stop handoff for that repository or **Exclude…** to keep a skipped repository
  out of automatic setup. Use **Enable…** to include it again. Exclusions and recovery data stay in place.
  If setup stops partway through, leave any installed exclusions in place and retry.

### Starting a project on either device

With both options on, create a repository in a synced project directory and save your files.
Let Syncthing copy the directory to the other device. Choose **Check All** to run discovery
immediately or wait for the next scan. You can switch when that repository shows **Ready**. A new
repository can show **No commits** and still be ready. Keep the same branch name on both
devices through the first commit. You don't need to push or clone it.

SyncBar checks the same relative path on both devices. When one side has no `.git` entry and the
[checked files](#what-transfers) match, it builds and verifies a new Git database for that device.
Setup leaves working files untouched and never replaces an existing `.git` file or directory.
If both checkouts already exist, they must agree on the active branch, commit, staging and saved files before enrollment.
Other local branches can differ. SyncBar checks them on the next pass before showing **Ready**.
If a check fails, expand the **Skipped** row to see why.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/git-handoff-light.png">
  <img src="docs/git-handoff-dark.png" width="880" alt="Git Handoff with Create missing checkouts enabled and a Ready project with no commits">
</picture>

### Switching devices

**Before switching**, save your files, stop editing and pause any agents. Click the folder's Git Handoff
summary in the menu bar. Search by repository or active branch, then click the circular arrow next to the repository
or expand it and choose **Check Now**. Keep both devices connected until you see a fresh **Ready** for that row.

**Ready covers all local branches.** At the last check, both devices had the same local branch names
and commit IDs, active branch, staging area and checked files. You can commit on `topic` and switch back
to `main` before the check. SyncBar still transfers `topic`. It doesn't lock either device or see unsaved
editor changes.

Checks can transfer Git changes in either direction. **Check All** checks every enrolled repository in the
folder and runs discovery if enabled. While SyncBar is running and the folder is idle, automatic checks
normally run about every 20–30 seconds. Large repositories can take longer. Automatic retries for a blocked
repository start after one minute and double up to five minutes. A manual check skips this retry delay
but still respects the [five-minute wait for an automatic merge](#automatic-merges).
You can pause sync during a check. After resuming, wait for a new **Ready** before switching.

Filter by status and expand a row to see details for both devices.

- **Skipped** means automatic setup couldn't enroll this checkout. Check the reason, correct it and choose
  **Retry Setup…** or **Check All**. Make sure the folder is included in file sync on both devices.
- **Waiting** means file sync is still running, Git is busy, the checkout changed during the check
  or SyncBar is waiting for five quiet minutes before a possible merge. While the server is offline,
  every repository waits, and checks start again once it's back.
  SyncBar retries on its normal schedule. If it persists, check for unfinished Git operations, unsynced
  files, different executable permissions and conflicting ignore rules.
- **Review** means the active branch, staging and saved files matched, but one or more inactive branches
  need attention. Other compatible branches keep syncing. Expand the row to see the affected branches
  and both commit IDs. Wait for **Ready** before switching devices.
- **Blocked** means stop switching. If Git changed independently on both devices, SyncBar won't pick a winner.
  Back up both copies and compare `git status`, `git diff --cached` and `git log` on each. Pause file sync before
  any repair that could change working files. Reconcile in Git, then check again.

### Automatic merges

For example, you commit a layout change on the Mac and a new guide on the server. Syncthing delivers
both files to both devices, but each copy of `main` only has one of the two commits. SyncBar can
keep both histories without changing any saved files.

SyncBar shows **Waiting** and allows **five minutes without changes on either device** before
attempting a merge. A new commit, staging change or saved file change restarts the wait.
**Check Now** and **Check All** recheck both devices without skipping the wait. Restarting SyncBar
starts a fresh wait. One-way handoffs still run as soon as the devices are ready.

On each check, SyncBar requires both tips to have advanced independently from the last shared commit
on the same active branch. Each must change a separate set of paths since their common ancestor.
Neither device can have staged changes. Both devices independently compute the merge using temporary
indexes and check its contents, symlink targets and executable bits against all checked files.
Extra untracked files, overlapping changes, submodules or a different result on either device prevent
an automatic merge. The usual review controls remain available.

When both devices agree, SyncBar creates one unsigned merge commit as `SyncBar <syncbar@localhost>`,
with the Mac commit first and the server commit second. It backs up the original tips and indexes,
then advances both copies. Nothing is pushed. If the connection drops after the server advances,
SyncBar can finish the same merge on the next check if the Mac's original Git state is still intact.
Wait for **Ready** before switching.

### What transfers

**Syncthing** carries saved working files, including new files and deletions, subject to its ignore rules.
File sync continues if Git Handoff is blocked, off or SyncBar quits. Concurrent edits can still conflict.
Keep independent backups and consider enabling Syncthing file versioning on both devices.

**Git Handoff** transfers all local branches, their commits and staged changes over SSH. **Staged and
committed content can transfer even when Syncthing excludes it.** The receiving checkout keeps its working
files. SyncBar never pushes to a Git hosting service. Remote-tracking branches, tags, stashes, remotes, configuration,
hooks and reflogs stay local. Set up a remote separately on a new checkout if you plan to push from there.

SyncBar compares tracked files and eligible untracked files, including symlink targets and executable bits.
If Git starts or stops tracking a file, SyncBar compares both sides using the sender's index. This handles
`git add -f` and files removed from the index with `git rm --cached` and then ignored. The comparison skips
untracked files ignored by repository rules, untracked `.DS_Store` files, Syncthing control files and untracked
paths covered by simple literal exclusions shared by both devices. Complex ignore patterns can still leave
a check waiting for matching files.

SyncBar copies newly created local branches in both directions, including on the first check after updating
an existing installation. If a previously synced branch is deleted on one device while the surviving device
is still at the last shared commit, SyncBar automatically deletes the surviving branch (saving a local backup
ref first) when it is not checked out in any worktree and its commit is already reachable from another
surviving agreed branch (such as `HEAD`). Unmerged or worktree-occupied deletions are held in **Review** so
you can choose to delete the surviving copy or restore the deleted one.
SyncBar fast-forwards inactive branches automatically unless that would undo a known rewind. A name
collision, a branch in use by a receiving worktree or a history rewrite affects only the branches involved.
If a rebase leaves one side at the last shared commit, **Replace Branch Tip…** can move that unchanged
side to the other history. Compare both histories before confirming. If both sides moved or SyncBar has
no record of a shared tip, reconcile in Git and check again. Inactive updates leave the active checkout
and staging area untouched.

SyncBar records a verified active checkout even if another file starts syncing or a different branch needs
review. If one or more commits (or further staging changes) arrive on the sending device before that
verification completes, SyncBar can finish the handoff automatically when the sender fast-forwards on the
same branch, the saved files match, and the receiver confirms with an unused receipt that its active branch,
reflogs and staged index have not changed since SyncBar delivered the staging state. For a single matching
commit, this advances only the branch tip while preserving the index. An intentional soft reset can look
identical. Without proof of delivery, **Advance Branch…** or checkout review asks you to confirm the device
and commits. Leave the branch alone if the reset was intentional. A stale preview cannot authorize a
different update.

An amend, `git reset --soft` or completed rebase can rewrite the active branch on the other device only if
its branch, commit and staging area still match the last agreed state. SyncBar backs up the old Git state.
When switching branches, an existing destination branch must already match or be able to fast-forward.
If `fix` on the receiver clashes with `fix/login`, SyncBar names the conflict before sending the Git objects.
Choose a compatible name on the sending device and check again.

### Submodules with their own Git Handoff

If an existing checkout becomes a submodule, leave both repositories enabled. SyncBar recognizes
the relationship automatically. For manual setup, pair the submodule first, then the parent. With
automatic setup, **Check All** discovers both and checks the child first.

The child must have its own `.git` directory at the same path on both devices in the same share.
The parent’s staging area must declare that path in `.gitmodules`. SyncBar checks each checkout’s
identity and requires the recorded commit to be present in the child on both devices. The child’s
current branch can be ahead of that commit and can have its own staged and unstaged changes.

The parent syncs the recorded commit as part of its own staging area and history. SyncBar never
uses the URL or update commands in `.gitmodules`, initializes a missing submodule or switches the
child to the recorded commit. If the child needs attention, check its row first. A submodule with
a `.git` file pointing to another Git directory cannot be enrolled independently. You can turn off
handoff for just the parent and keep file sync and the other repositories’ handoffs running.

### Setup requirements

Use a two-way folder shared with one trusted SSH server. Both devices need conflict copies enabled,
Python 3.9+ and Git 2.48+ at `/usr/bin/git`. SyncBar uses `/usr/bin/python3` on the Mac and `python3` over
non-interactive SSH with a known host key. No helper is installed on the server.

- Automatic setup looks for main checkouts indexed by Syncthing on both devices, including independent
  repositories nested inside other projects. Check each repository separately. Discovery skips symbolic
  links, linked worktrees and common dependency or build directories such as `node_modules`, `vendor` and `.build`.
- SyncBar checks repository integrity during setup. It identifies a checkout by its path and the inode of
  its `.git` directory, so a change in disk device number alone won't invalidate it. If a checkout moves
  or is replaced, verify both copies and set up handoff again.
- Registered linked worktrees, including those under `.claude/worktrees`, can coexist with the main checkout.
  Handoff leaves them alone and protects branches checked out there. Configure Syncthing ignores separately
  for any working files you want to keep local. SyncBar runs its Git commands with hooks disabled.
  Symlinked hooks can stay in place.
- Unpaired submodules, shallow or sparse checkouts, split indexes, unfinished Git operations and detached HEAD are
  unsupported. Large histories and initial setups stream directly over SSH with no fixed pack-size cap,
  reusing large working files that Syncthing has already synced whenever their Git hashes match.

### Recovering existing Git conflicts

Even a background fetch can update several Git files. Choosing individual conflict copies can combine incompatible
parts of two repositories or hide a stash. **Activity › Conflicts** groups Git data by repository and blocks file
replacement and bulk cleanup for those copies.

1. Stop edits, agents and Git operations. Pause sync and back up each entire checkout on both devices, including
   hidden files and untracked work, outside the shared folder. Verify the backups before changing anything.
2. While paused, put the repository's `.git` exclusion first on **both** devices. Copy the rules from Activity
   into Ignore Patterns on each device. Use `/.git` for a checkout at the root of a share.
   [Ignore patterns are local](https://docs.syncthing.net/users/ignoring.html). Excluding files leaves existing
   copies on disk even when they disappear from Activity.
3. Check branches, staged changes and stashes on each device. Preserve any unique work and move only verified
   conflict copies outside the share. Run [`git fsck --full`](https://git-scm.com/docs/git-fsck) in both checkouts.
   Keep sync paused if anything is missing, damaged or unclear.
4. Once healthy and matching, resume file sync and enable Git Handoff. If you prefer independent projects,
   exclude the entire repository on both devices and transfer changes through Git.

### Git Handoff recovery data

Before it changes an existing checkout's active branch or index, SyncBar saves the previous index and a `state.json` in
`.git/syncbar-backups/<id>/`. Local refs under `refs/syncbar/backups/<id>/` retain the old commit, staged tree
and any separate previous branch tip. Inspect them with `git for-each-ref refs/syncbar/backups`. For example,
`git diff refs/syncbar/backups/<id>/head refs/syncbar/backups/<id>/index` shows the previous staged changes.
Before the first commit, the backup has no previous branch tip. If there was no index file, `state.json`
records `indexPresent` as false and the index ref points to an empty tree.
Inactive branch updates and advances that only move the active branch use a separate Git ref transaction.
Previous tips are kept under
`refs/syncbar/backups/<id>/branches/<name>` without a separate index backup.
For a staging transfer, `delivered` in the backup directory records the receiver’s Git metadata after
the write. Automatic recovery marks that receipt `consumed`. Old backups by themselves cannot authorize a change.
These backups accumulate locally. A mirror push can publish backup refs, including previously staged content.
They don't back up unstaged or untracked files.

Git prepares the active branch update before SyncBar writes a `pending` marker. If Git rejects the update during
preparation, fix the cause and check again. The helper handles termination signals during a timeout so it
can release its own index lock. A force quit or power loss can still leave a lock behind.

If a transfer is interrupted, a `pending` file can remain in `.git/syncbar-backups`. It identifies the affected
backup and blocks further transfers. Pause sync, preserve both repositories and compare the saved state against
the current branch, index and working files in a separate copy. Don't delete a lock, clear the marker or overwrite
an index until you've verified the recovery and confirmed no Git process is active.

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
