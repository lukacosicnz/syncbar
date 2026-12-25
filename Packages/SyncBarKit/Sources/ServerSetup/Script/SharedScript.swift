extension RemoteScript {
    /// What setting up and removing have in common: reporting, the manifest, and finding out about the server.
    static let shared = #"""
    set -u
    export LC_ALL=C
    TMP='' FETCHING='' DAEMON='' LIMIT='' TOO_OLD='' RUNNING='' HOME_FLAG='' INSTALLED=no VERSION='' SYNCTHING='' OWN_ID='' UNIT=''
    STATE=$HOME/.local/state/syncbar
    MANIFEST=$STATE/manifest

    have() { command -v "$1" >/dev/null 2>&1; }

    # Says what is going on. The app sets MARK and reads these lines; without it a person is reading.
    # Printing fails once nobody is listening any more (cancelled, connection lost), and then so do we:
    # nothing should go on changing the server unattended.
    report() {
      what=$1
      shift
      text=$(printf '%s' "$*" | tr '\n\r\t' '   ' | tr -d '\000-\037\177')
      if [ -n "$MARK" ]; then
        printf '%s %s %s\n' "$MARK" "$what" "$text" || exit 1
        return 0
      fi
      case $what in
        finish) printf '[ok] %s\n' "${text#* }" ;;
        warn) printf '\n[note] %s\n\n' "$text" ;;
        fail) printf '\n[failed] %s\n' "${text#* }" ;;
        end) printf '\nThis server’s device ID, to paste into SyncBar:\n\n  %s\n\n' "$OWN_ID" ;;
      esac
    }

    # fail <kind> <message>: explains what went wrong and stops. `tidy` cleans up behind it.
    fail() {
      report fail "$@"
      exit 1
    }

    # The manifest lists what was created here, so that removing it later undoes that and nothing else.
    # Each entry is written before the thing it describes: even a setup that was cut off can be undone.
    # There's a password in it, so only this account may read it.
    remember() {
      if [ ! -f "$MANIFEST" ]; then
        made=
        for dir in .local .local/state .local/state/syncbar; do
          [ ! -d "$HOME/$dir" ] || continue
          mkdir "$HOME/$dir" || fail other "“$HOME/$dir” couldn’t be created on the server."
          made="$made $dir"
        done
        (
          umask 077
          {
            echo '# What SyncBar set up on this server. Needed to remove it again.'
            for dir in $made; do echo "dir=$HOME/$dir"; done
          } >"$MANIFEST"
        ) || fail other "“$MANIFEST” couldn’t be written on the server."
      fi
      grep -qxF -e "$1" "$MANIFEST" || printf '%s\n' "$1" >>"$MANIFEST" ||
        fail other "“$MANIFEST” couldn’t be written on the server."
    }

    # If the shorter list can't be written, say because the disk is full, the old one has to stay.
    forget() {
      if (umask 077 && grep -vxF -e "$1" "$MANIFEST" >"$MANIFEST.new") && [ -s "$MANIFEST.new" ]; then
        mv "$MANIFEST.new" "$MANIFEST"
      else
        rm -f "$MANIFEST.new"
      fi
    }

    # recall <key>: every value remembered under the key, oldest first.
    recall() {
      [ ! -f "$MANIFEST" ] || sed -n "s/^$1=//p" "$MANIFEST"
    }

    # Like `mkdir -p`, but remembers each directory it had to create.
    make_dir() {
      [ ! -d "$1" ] || return 0
      make_dir "$(dirname "$1")" || return 1
      remember "dir=$1" # The first call makes ~/.local/state on the way.
      [ -d "$1" ] || mkdir "$1" || { forget "dir=$1"; return 1; }
    }

    # Deletes the directories made by the setup, innermost first and only if they're empty.
    remove_made_dirs() {
      made=$(recall dir | sed -n '1!G;h;$p')
      rm -f "$MANIFEST"
      printf '%s\n' "$made" | while IFS= read -r dir; do
        [ -z "$dir" ] || rmdir "$dir" 2>/dev/null
      done
    }

    # Runs on every way out.
    tidy() {
      status=$?
      trap - EXIT HUP INT PIPE TERM
      # Waits for its end, or it could still put a file into the folder that's deleted next.
      [ -z "$FETCHING" ] || { kill "$FETCHING"; wait "$FETCHING"; } 2>/dev/null
      [ -z "$TMP" ] || rm -rf "$TMP"
      # Got no further than making empty directories, say because the download failed: leave no trace.
      if [ -f "$MANIFEST" ] && ! grep -qv -e '^#' -e '^dir=' "$MANIFEST"; then remove_made_dirs; fi
      exit "$status"
    }

    # The account's cron jobs, maybe none. Fails if they can't be read: they can only be written as a whole, and
    # somebody else's would be gone.
    cron_table() {
      if jobs=$(crontab -l 2>/dev/null); then
        [ -z "$jobs" ] || printf '%s\n' "$jobs"
        return 0
      fi
      case $(crontab -l 2>&1) in *'no crontab'* | *'No such file'*) return 0 ;; esac
      return 1
    }

    # Turns a path as people write it into an absolute one.
    absolute() {
      path=${1%/}
      case $path in
        '') path=$1 ;;
        '~') path=$HOME ;;
        '~/'*) path=$HOME/${path#??} ;;
        /*) ;;
        *) path=$HOME/$path ;;
      esac
      printf '%s' "$path"
    }

    # And back into the short form for display.
    short() {
      case $1 in
        "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
        *) printf '%s' "$1" ;;
      esac
    }

    look_around() {
      report begin connect
      OS=$(uname -s)
      MACHINE=$(uname -m)
      USER_ID=$(id -u)
      USER_NAME=$(id -un)

      case $OS in
        Linux)
          SYSTEM=Linux PLATFORM=linux
          [ ! -r /etc/os-release ] || SYSTEM=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-Linux}}") ;;
        Darwin) SYSTEM="macOS $(sw_vers -productVersion 2>/dev/null)" PLATFORM=macos ;;
        *) fail system "$OS" ;;
      esac
      case $MACHINE in
        x86_64 | amd64) PLATFORM=$PLATFORM-amd64 PROCESSOR=x86-64 ;;
        aarch64 | arm64) PLATFORM=$PLATFORM-arm64 PROCESSOR='64-bit ARM' ;;
        arm*) PLATFORM=$PLATFORM-arm PROCESSOR='32-bit ARM' ;;
        i?86 | x86) PLATFORM=$PLATFORM-386 PROCESSOR='32-bit x86' ;;
        riscv64) PLATFORM=$PLATFORM-riscv64 PROCESSOR=RISC-V ;;
        *) fail system "$SYSTEM with a $MACHINE processor" ;;
      esac
      [ "$OS" != Darwin ] || PLATFORM=macos-universal
      { [ -d "$HOME" ] && [ -w "$HOME" ]; } ||
        fail other "The home folder of “$USER_NAME” on the server ($HOME) isn’t writable, and everything is kept there."

      # Non-interactive ssh sessions get a short PATH and often lack XDG_RUNTIME_DIR, which
      # `systemctl --user` needs. Settings meant for another Syncthing would only get in the way.
      PATH=$PATH:$HOME/.local/bin:$HOME/bin:/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/sbin
      export PATH XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$USER_ID}"
      unset STHOMEDIR STCONFDIR STDATADIR STGUIADDRESS STGUIAPIKEY STNORESTART
      if timeout 5 true 2>/dev/null; then LIMIT='timeout 60'; fi

      # Where Syncthing keeps its configuration: any of the places it uses itself, or else the last one.
      if [ "$OS" = Darwin ]; then
        CONFIG="$HOME/Library/Application Support/Syncthing"
      else
        for CONFIG in "${XDG_CONFIG_HOME:-$HOME/.config}/syncthing" "$HOME/.config/syncthing" \
          "${XDG_STATE_HOME:-$HOME/.local/state}/syncthing" "$HOME/.local/state/syncthing"; do
          [ ! -f "$CONFIG/config.xml" ] || break
        done
      fi
    }

    # Prints the version of a Syncthing program, or nothing if it doesn't run.
    version_of() {
      "$1" --version 2>/dev/null | sed -n 's/^syncthing \(v[0-9][^ ]*\).*/\1/p' | head -n 1
    }

    # find_syncthing [prefix]: finds a Syncthing to use, first of all the one an earlier setup installed
    # or the one that's running. Anything from v1.27 on will do, optionally only versions that start with
    # the prefix. Notes the version of an older one in TOO_OLD.
    find_syncthing() {
      for candidate in "$(recall binary)" "$(running_program)" "$(command -v syncthing)" \
        "$HOME/.local/bin/syncthing" /usr/local/bin/syncthing /usr/bin/syncthing /opt/homebrew/bin/syncthing; do
        [ -x "$candidate" ] || continue
        # The snap isn't allowed to touch hidden folders, and so can't use the standard configuration.
        case $candidate in /snap/*) continue ;; esac
        VERSION=$(version_of "$candidate")
        case $VERSION in
          v0.* | v1.[0-9].* | v1.1[0-9].* | v1.2[0-6].*) TOO_OLD=${VERSION#v} ;;
          "${1:-v}"*) SYNCTHING=$candidate; return 0 ;;
        esac
      done
      return 1
    }

    running_program() {
      for process in $(running_processes); do
        if [ "$OS" = Darwin ]; then ps -o comm= -p "$process"; else readlink "/proc/$process/exe" 2>/dev/null; fi
      done | head -n 1
    }

    # The IDs of the Syncthings this account runs. The `pgrep` of BusyBox can't be asked for those of one account,
    # so on Linux the owner is looked up for each of them.
    running_processes() {
      if [ "$OS" = Darwin ]; then
        pgrep -u "$USER_ID" -x syncthing
        return 0
      fi
      for process in $(pgrep -x syncthing 2>/dev/null); do
        ! grep -q "^Uid:[^0-9]*${USER_ID}[^0-9]" "/proc/$process/status" 2>/dev/null || echo "$process"
      done
    }

    # Asks the running Syncthing. The address and API key come from CONFIG and never leave the server.
    api() {
      $LIMIT "$SYNCTHING" cli --home="$CONFIG" "$@"
    }

    # Succeeds if the Syncthing that uses CONFIG is up, and notes its device ID.
    answers() {
      OWN_ID=$(api show system 2>/dev/null | sed -n 's/.*"myID": *"\([A-Z0-9-]*\)".*/\1/p')
      [ -n "$OWN_ID" ]
    }

    # Changing settings with another major version could drop the ones it doesn't know about.
    use_matching_version() {
      running=$(api show version 2>/dev/null | sed -n 's/.*"version": *"\(v[0-9][^"]*\)".*/\1/p')
      case $running in
        "${VERSION%%.*}".*) ;;
        v*) find_syncthing "${running%%.*}." || fail other "The server runs Syncthing ${running#v}, but its program file wasn’t found." ;;
      esac
      VERSION=${running:-$VERSION}
    }

    # The server's settings for the Mac: `mac name get`, `mac paused set false`.
    mac() {
      api config devices "$MAC_ID" "$@" 2>/dev/null | tail -n 1
    }

    # What can keep Syncthing running here: system (systemd, as root), user (systemd, for this account),
    # launchd, or cron where there's neither.
    find_manager() {
      MANAGER=cron
      if [ "$OS" = Darwin ]; then
        MANAGER=launchd
        return 0
      fi
      case $(systemctl is-system-running 2>/dev/null) in '' | offline | unknown) return 0 ;; esac
      if [ "$USER_ID" = 0 ]; then
        MANAGER=system
      elif systemctl --user show-environment >/dev/null 2>&1; then
        MANAGER=user
      fi
    }

    unit() {
      if [ "$MANAGER" = system ]; then systemctl "$@"; else systemctl --user "$@"; fi
    }
    """#
}
