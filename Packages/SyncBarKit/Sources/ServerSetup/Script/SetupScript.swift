extension RemoteScript {
    /// Installs, configures, starts and pairs. Every step first looks whether there's anything left to do,
    /// so running it again is quick and changes nothing.
    static let setup = #"""
    # --- 1. Look at the system -----------------------------------------------------------------------

    step_connect() {
      look_around
      BASE=$(absolute "$BASE_DIR")
      # Folders have to be able to go where they were asked to. Better to find out before installing.
      # With an existing setup the owner's own default may apply instead, so that case is checked later.
      if [ ! -f "$CONFIG/config.xml" ]; then
        nearest=$BASE
        while [ ! -e "$nearest" ]; do nearest=$(dirname "$nearest"); done
        { [ -d "$nearest" ] && [ -w "$nearest" ]; } || base_not_writable
      fi
      report finish connect "$SYSTEM, $PROCESSOR"
    }

    base_not_writable() {
      fail other "“$USER_NAME” isn’t allowed to create “$BASE” on the server. Choose a folder inside the home folder, such as ~/Sync."
    }

    # --- 2. Install Syncthing, unless it's there -----------------------------------------------------

    step_install() {
      report begin install
      if find_syncthing; then
        report finish install "Syncthing ${VERSION#v} is already installed"
        return 0
      fi
      # Root's home is off limits to services on systems with SELinux, but /usr/local/bin isn't.
      BIN_DIR=$HOME/.local/bin
      if [ "$USER_ID" = 0 ] && [ "$OS" = Linux ]; then BIN_DIR=/usr/local/bin; fi
      # An old Syncthing that's in use, or in the way, belongs to somebody. Replacing it isn't up to us.
      in_the_way=
      if [ -e "$BIN_DIR/syncthing" ] && [ "$(recall binary)" != "$BIN_DIR/syncthing" ]; then in_the_way=yes; fi
      if [ -n "$TOO_OLD" ] && { [ -n "$in_the_way" ] || [ -f "$CONFIG/config.xml" ]; }; then
        fail other "The server has Syncthing $TOO_OLD, which is too old to be set up from here. Update it to 1.27 or later, then try again."
      elif [ -n "$in_the_way" ]; then
        fail other "The server already has “$(short "$BIN_DIR/syncthing")”, but it doesn’t run. Remove or repair it, then try again."
      fi
      have tar || [ "$OS" = Darwin ] || fail tool tar
      have sha256sum || have shasum || have openssl || fail tool sha256sum

      # `df -P` prints one line per disk. The free space, in KB, stands before the percentage.
      free=$(df -Pk "$HOME" 2>/dev/null | sed -n '2s/.* \([0-9][0-9]*\)  *[0-9][0-9]*% .*/\1/p')
      [ "${free:-1000000}" -ge 200000 ] || fail space "Only $((free / 1024)) MB are free."

      make_dir "$BIN_DIR" || fail other "“$BIN_DIR” couldn’t be created on the server."
      # In the home folder, not in /tmp: that can be too small, and this is where the space was checked.
      remember "dir=$STATE"
      TMP=$(mktemp -d "$STATE/download.XXXXXX") || fail other "No temporary folder could be created on the server."

      release_for "$PLATFORM"
      if ! { fetch "$TMP/archive" && [ "$(sha256 "$TMP/archive")" = "$ASSET_SHA256" ]; }; then
        echo "The server couldn't download it by itself."
        receive "$TMP/archive"
      fi
      if [ "$OS" = Darwin ]; then
        unzip -q "$TMP/archive" -d "$TMP"
      else
        tar -xzof "$TMP/archive" -C "$TMP"
      fi || fail other "The download couldn’t be unpacked on the server."
      # A Mac can also tell who made it: Kastelo AB, the company behind Syncthing's Mac builds.
      [ "$OS" != Darwin ] || codesign --verify --strict \
        -R='anchor apple generic and identifier "syncthing" and certificate leaf[subject.OU] = "LQE5SYM783"' \
        "$TMP"/syncthing-*/syncthing || fail checksum

      # Try it before putting it in place: the home folder could be on a disk that forbids programs.
      chmod 755 "$TMP"/syncthing-*/syncthing
      VERSION=$(version_of "$TMP"/syncthing-*/syncthing)
      [ -n "$VERSION" ] || fail other "Syncthing was downloaded, but the server refuses to run it."
      SYNCTHING=$BIN_DIR/syncthing
      remember "binary=$SYNCTHING"
      mv -f "$TMP"/syncthing-*/syncthing "$SYNCTHING" || fail other "“$SYNCTHING” couldn’t be written on the server."
      INSTALLED=yes
      report finish install "Installed Syncthing ${VERSION#v}"
    }

    # Downloads the release. Runs in the background so that a cancelled setup is noticed within a second.
    fetch() {
      [ -n "$ASSET_URL" ] || return 1
      echo "Downloading $ASSET_URL"
      if have curl; then
        curl -fsSL --connect-timeout 15 --speed-limit 1000 --speed-time 30 -o "$1" "$ASSET_URL" &
      elif have wget; then
        wget -q -T 30 -O "$1" "$ASSET_URL" &
      else
        echo "Neither curl nor wget is installed."
        return 1
      fi
      FETCHING=$!
      seconds=0
      while kill -0 "$FETCHING" 2>/dev/null; do
        sleep 1
        report alive
        seconds=$((seconds + 1))
        [ $((seconds % 5)) -ne 0 ] || echo "$(($(wc -c 2>/dev/null <"$1" || echo 0) / 1000000)) of $((ASSET_SIZE / 1000000)) MB"
      done
      wait "$FETCHING"
      fetched=$?
      FETCHING=
      return "$fetched"
    }

    # Asks the app to download the release on the Mac and send it through this connection. A server
    # without internet access, with outdated certificates or without curl can be set up that way too.
    receive() {
      [ -n "$MARK" ] || fail download "The server couldn’t download Syncthing from GitHub."
      report send "$PLATFORM"
      cat <&3 >"$1"
      [ "$(sha256 "$1")" = "$ASSET_SHA256" ] || fail checksum
    }

    sha256() {
      if have sha256sum; then
        sha256sum <"$1"
      elif have shasum; then
        shasum -a 256 <"$1"
      else
        openssl dgst -sha256 <"$1"
      fi | sed -n 's/.*\([0-9a-f]\{64\}\).*/\1/p'
    }

    # --- 3. Configuration and service ----------------------------------------------------------------

    step_configure() {
      report begin configure
      if [ -f "$CONFIG/config.xml" ]; then
        seconds=0
        until answers; do
          [ -n "$(running_processes)" ] || break
          # It's running, so it may just have started and still be busy with its database.
          [ "$seconds" -lt 60 ] || fail other "Syncthing is running on the server, but it doesn’t answer. Its web interface may be switched off, and the setup needs that."
          sleep 1
          report alive
          seconds=$((seconds + 1))
        done
        if [ -n "$OWN_ID" ]; then
          use_matching_version
          RUNNING=yes
          report finish configure "Uses the Syncthing setup that’s already there"
          return 0
        fi
        # Syncthing finds a database that's kept apart from the configuration only by itself. There's none yet if an
        # earlier setup, which noted the user name below, stopped before the first start.
        if ls -d "$CONFIG"/index-* >/dev/null 2>&1 || [ -n "$(recall web-user)" ]; then HOME_FLAG="--home=$CONFIG"; fi
      else
        HOME_FLAG="--home=$CONFIG"
        make_dir "$(dirname "$CONFIG")"
        # Only a folder that's new or empty is ours to delete again.
        is_ours=yes
        [ -z "$(ls -A "$CONFIG" 2>/dev/null)" ] || is_ours=
        # Creates keys and a configuration with ports nobody else uses. The web interface of
        # Syncthing can only be reached from the server itself (127.0.0.1), and that's how it stays.
        # Other people may have an account here, though, so it gets a password as well. You find it in
        # the manifest. The app doesn't need it: it uses the API key, which only this account can read.
        password=$(tr -dc 0-9a-f </dev/urandom 2>/dev/null | head -c 32)
        [ "${#password}" -eq 32 ] || fail other "The server couldn’t make up a password for the web interface of Syncthing."
        printf '%s\n' "$password" | STNODEFAULTFOLDER=1 "$SYNCTHING" generate --home="$CONFIG" --gui-user="$USER_NAME" --gui-password=- ||
          fail other "Syncthing couldn’t create its configuration in “$(short "$CONFIG")”."
        # The one exception to noting things first. If this fails, the owner may set up a Syncthing of their
        # own in the same place, and removing ours would delete its keys.
        [ -z "$is_ours" ] || remember "config=$CONFIG"
        remember "web-user=$USER_NAME"
        # Not with `remember`: that passes it to a program, and other accounts can see what programs are started with.
        printf 'web-password=%s\n' "$password" >>"$MANIFEST"
      fi

      find_manager
      case $MANAGER in
        system | user) add_unit ;;
        launchd) add_agent ;;
        cron) add_cron_line ;;
      esac
    }

    add_unit() {
      # Set up for the whole system by an administrator, but switched off at the moment.
      UNIT=syncthing@$USER_NAME.service
      if [ "$(systemctl is-enabled "$UNIT" 2>/dev/null)" = enabled ]; then
        [ "$MANAGER" = system ] || fail other "Syncthing is already set up on the server, but it’s stopped. Start it with “sudo systemctl start $UNIT” and try again."
        report finish configure "Uses the service that’s already there"
        return 0
      fi

      UNIT=syncthing.service
      if [ "$MANAGER" = system ]; then
        UNIT_DIR=/etc/systemd/system TARGET=multi-user.target AFTER=After=network.target
      else
        UNIT_DIR=$HOME/.config/systemd/user TARGET=default.target AFTER=
      fi
      if unit_exists; then
        if ! unit is-enabled --quiet "$UNIT" 2>/dev/null; then
          remember "enabled=$UNIT"
          unit enable "$UNIT" || fail service "The service that’s already on the server couldn’t be switched on."
        fi
      else
        make_dir "$UNIT_DIR" || fail other "“$UNIT_DIR” couldn’t be created on the server."
        remember "unit=$UNIT_DIR/$UNIT"
        write_unit >"$UNIT_DIR/$UNIT"
        { unit daemon-reload && unit enable "$UNIT"; } || fail service "The new service couldn’t be switched on."
      fi
      [ "$MANAGER" = system ] || stay_after_logout
      report finish configure "Runs in the background and starts with the server"
    }

    # Is there a unit to use? Yes if it's from an earlier setup or the owner wrote it, and yes if it came
    # with the package of the Syncthing that was found.
    unit_exists() {
      [ ! -e "$UNIT_DIR/$UNIT" ] || return 0
      case $(unit show -p ExecStart "$UNIT" 2>/dev/null) in *"path=$SYNCTHING "*) return 0 ;; esac
      return 1
    }

    # The unit Syncthing comes with, apart from the paths. Syncthing exits with 3 to be restarted, and
    # with 4 after updating itself.
    write_unit() {
      command="\"$(in_unit "$SYNCTHING")\" serve --no-browser --no-restart"
      [ -z "$HOME_FLAG" ] || command="$command \"$(in_unit "$HOME_FLAG")\""
      cat <<UNIT
    [Unit]
    Description=Syncthing, set up by SyncBar
    Documentation=https://docs.syncthing.net/
    StartLimitIntervalSec=60
    StartLimitBurst=4
    $AFTER

    [Service]
    Environment="HOME=%h"
    Environment="STLOGFORMATTIMESTAMP="
    Environment="STLOGFORMATLEVELSTRING=false"
    Environment="STLOGFORMATLEVELSYSLOG=true"
    ExecStart=$command
    Restart=on-failure
    RestartSec=1
    SuccessExitStatus=3 4
    RestartForceExitStatus=3 4
    SystemCallArchitectures=native
    MemoryDenyWriteExecute=true
    NoNewPrivileges=true

    [Install]
    WantedBy=$TARGET
    UNIT
    }

    # Percent signs have a meaning in units.
    in_unit() {
      printf '%s' "$1" | sed 's/%/%%/g'
    }

    # systemd stops everything an account runs when it logs out, unless it's told to let it linger.
    stay_after_logout() {
      ! lingers || return 0
      remember linger=on
      loginctl --no-ask-password enable-linger
      if ! lingers; then
        forget linger=on
        report warn "Syncing stops whenever “$USER_NAME” isn’t logged in to the server. To keep it running, enter this on the server once: sudo loginctl enable-linger $USER_NAME"
      fi
    }

    lingers() {
      [ "$(loginctl show-user "$USER_NAME" -p Linger 2>/dev/null)" = Linger=yes ]
    }

    add_agent() {
      AGENT=$HOME/Library/LaunchAgents/net.syncthing.syncthing.plist
      for file in "$HOME"/Library/LaunchAgents/*yncthing*.plist; do
        [ ! -f "$file" ] || AGENT=$file
      done
      if [ ! -f "$AGENT" ]; then
        make_dir "$HOME/Library/LaunchAgents" || fail other "“~/Library/LaunchAgents” couldn’t be created on the server."
        remember "agent=$AGENT"
        write_agent >"$AGENT"
      fi
      report finish configure "Runs in the background whenever “$USER_NAME” is logged in"
    }

    write_agent() {
      cat <<AGENT
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>net.syncthing.syncthing</string>
      <key>ProgramArguments</key>
      <array>
        <string>$(in_xml "$SYNCTHING")</string>
        <string>serve</string>
        <string>--no-browser</string>
        <string>--no-restart</string>
        <string>--logfile=default</string>
      </array>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
      <key>ProcessType</key><string>Background</string>
    </dict>
    </plist>
    AGENT
    }

    in_xml() {
      printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
    }

    add_cron_line() {
      command="$(in_cron "$SYNCTHING") serve --no-browser --logfile=default"
      [ -z "$HOME_FLAG" ] || command="$command $(in_cron "$HOME_FLAG")"
      line="@reboot $command >/dev/null 2>&1 # Added by SyncBar"
      if ! table=$(cron_table); then
        no_cron
      else
        case $table in
          *"$line"*) ;;
          *)
            remember cron=yes
            if ! { [ -z "$table" ] || printf '%s\n' "$table"; printf '%s\n' "$line"; } | crontab -; then
              forget cron=yes
              no_cron
            fi ;;
        esac
      fi
      report finish configure "Runs in the background"
    }

    no_cron() {
      report warn "Syncthing runs now, but it won’t start by itself after the server restarts: neither systemd nor cron can be used on this server."
    }

    # Quotes for the shell that cron uses, and for cron itself, where percent signs have a meaning.
    in_cron() {
      printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g; s/%/\\\\%/g")"
    }

    # --- 4. Start it ---------------------------------------------------------------------------------

    step_start() {
      report begin start
      if [ -n "$RUNNING" ]; then
        report finish start "Syncthing is already running"
      else
        case $MANAGER in
          system | user) unit start "$UNIT" || did_not_start ;;
          launchd) load_agent || did_not_start ;;
          cron) start_detached ;;
        esac
        # A small computer needs a moment for this, one with a large database more than that.
        seconds=0
        until answers; do
          [ "$seconds" -lt 90 ] || did_not_start
          ! gave_up || did_not_start
          sleep 1
          report alive
          seconds=$((seconds + 1))
        done
        report finish start "Syncthing is running"
      fi
      # Tells this Syncthing from one that comes after it.
      for id in $(recall own-device); do [ "$id" = "$OWN_ID" ] || forget "own-device=$id"; done
      remember "own-device=$OWN_ID"
      report fact device-id "$OWN_ID"
      name=$(uname -n)
      report fact name "${name%.local}"
      report fact user "$USER_NAME"
      report fact version "$VERSION"
      report fact tcp "$(listens_on tcp)"
      report fact quic "$(listens_on quic)"
      report fact firewall "$(firewall)"
    }

    # There's no use in waiting any longer once it has failed for good.
    gave_up() {
      case $MANAGER in
        system | user) unit is-failed --quiet "$UNIT" ;;
        cron) ! kill -0 "$DAEMON" 2>/dev/null ;;
        *) return 1 ;;
      esac
    }

    load_agent() {
      for domain in "gui/$USER_ID" "user/$USER_ID"; do
        launchctl bootstrap "$domain" "$AGENT" 2>/dev/null && return 0
        launchctl kickstart "$domain/$(basename "$AGENT" .plist)" 2>/dev/null && return 0
      done
      return 1
    }

    # Without a service manager, Syncthing has to outlive this session by itself. It also restarts itself
    # in this case, that's why there's no --no-restart.
    start_detached() {
      own_session=
      ! have setsid || own_session=setsid
      (
        trap '' HUP
        cd "$HOME" || exit
        exec $own_session "$SYNCTHING" serve --no-browser --logfile=default ${HOME_FLAG:+"$HOME_FLAG"} </dev/null >/dev/null 2>&1 3<&-
      ) &
      DAEMON=$!
    }

    # Shows the end of Syncthing's log and gives the last complaint in it as the reason.
    did_not_start() {
      case $MANAGER in
        user) log=$(journalctl --user -u "$UNIT" -n 20 --no-pager -o cat 2>/dev/null) ;;
        system) log=$(journalctl -u "$UNIT" -n 20 --no-pager -o cat 2>/dev/null) ;;
        *) log=$(tail -n 20 "$CONFIG/syncthing.log" 2>/dev/null) ;;
      esac
      [ -n "$log" ] || log=$(unit status "$UNIT" --no-pager -n 20 2>/dev/null)
      printf '%s\n' "$log"
      # What systemd says about it, that it failed, is only of interest if Syncthing itself said nothing.
      complaints=$(printf '%s\n' "$log" | grep -i -e error -e fail -e panic -e denied)
      reason=$(printf '%s\n' "$complaints" | grep -vF "${UNIT:-systemd}" | tail -n 1 | sed 's/ log\.pkg=[a-z]*//')
      reason=${reason:-$(printf '%s\n' "$complaints" | head -n 1)}
      fail service "${reason:-It stopped, or didn’t answer in time.}"
    }

    # listens_on <tcp|quic>: the port other computers connect to. 22000, unless that was taken.
    listens_on() {
      sed -n 's:.*<listenAddress>\([^<]*\)</listenAddress>.*:\1:p' "$CONFIG/config.xml" | while IFS= read -r address; do
        case $address in
          default | "$1"://* | "$1"[46]://*)
            # An IPv6 address has colons itself, but it's in brackets.
            port=$(printf '%s' "${address##*]}" | sed -n 's/.*:\([0-9][0-9]*\).*/\1/p')
            # With 0 it's another one after every start.
            [ "$port" = 0 ] || echo "${port:-22000}" ;;
        esac
      done | head -n 1
    }

    firewall() {
      if grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
        echo ufw
      elif [ "$(systemctl is-active firewalld 2>/dev/null)" = active ]; then
        echo firewalld
      fi
    }

    # --- 5. Introduce the Mac ------------------------------------------------------------------------

    step_pair() {
      report begin pair
      [ "$OWN_ID" != "$MAC_ID" ] || fail other "This is the Mac you’re using, not another computer."
      remember "mac=$MAC_ID"

      if api config devices list 2>/dev/null | grep -qx "$MAC_ID"; then
        [ "$(mac name get)" = "$MAC_NAME" ] || mac name set "$MAC_NAME"
        [ "$(mac paused get)" != true ] || mac paused set false
      else
        remember "device=$MAC_ID"
        api config devices add --device-id="$MAC_ID" --name="$MAC_NAME" --addresses=dynamic
        # Files as well, not only the lists of them. What doesn’t get smaller is sent as it is.
        mac compression set always
      fi
      # The Mac may share folders without anybody confirming that on the server.
      allow auto-accept-folders
      [ "$(mac auto-accept-folders get)" = true ] || fail other "Syncthing on the server didn’t accept this Mac."
      # As an introducer, the Mac tells the server about the other servers it shares the same folders
      # with. They then keep each other up to date while the Mac is asleep.
      if [ -n "$MEET_OTHERS" ]; then allow introducer; else take_back introducer; fi

      choose_base
      make_dir "$BASE" || base_not_writable
      report fact base "$(short "$BASE")"
      report fact installed "$INSTALLED"
      continue_old_copies
      contents=Folders
      [ -z "$UNTRUSTED" ] || contents='Encrypted copies'
      report finish pair "$contents from “$MAC_NAME” go to $(short "$BASE")$CONTINUED"
    }

    # Syncthing never puts a folder into a place that's taken. If an earlier setup was removed, its copies
    # are still here, but a folder that's shared again would go next to its old copy, and every file would be
    # sent once more. So each copy goes back into the settings if its marker says which folder it is. It isn't
    # shared with anybody until the Mac does that.
    continue_old_copies() {
      CONTINUED=
      for marker in "$BASE"/*/.stfolder/syncthing-folder-*.txt; do
        [ -f "$marker" ] || continue
        id=$(sed -n 's/^folderID: //p' "$marker" | head -n 1)
        [ -n "$id" ] || continue
        ! api config folders list 2>/dev/null | grep -qxF -e "$id" || continue
        copy=${marker%/.stfolder/*}
        if [ -f "$copy/.stfolder/syncthing-encryption_password_token" ]; then
          report warn "“$(short "$copy")” has an encrypted copy from an earlier setup. It can’t be continued: if you share the folder again, a new copy goes next to it."
        elif [ -n "$UNTRUSTED" ]; then
          report warn "“$(short "$copy")” has files from an earlier setup that aren’t encrypted. They stay readable until you delete them there."
        elif api config folders add --id="$id" --label="$(basename "$copy")" --path="$copy"; then
          # This one isn't a simple value, so it doesn't get its default that way.
          api config folders "$id" min-disk-free value set 1 && api config folders "$id" min-disk-free unit set %
          CONTINUED=', together with the ones that are already there'
        fi
      done
    }

    # allow <right>: switches it on for the Mac, and remembers that it was off if the owner of the server
    # had added the Mac before.
    allow() {
      [ "$(mac "$1" get)" != true ] || return 0
      recall device | grep -qx "$MAC_ID" || remember "$1=$MAC_ID"
      mac "$1" set true
    }

    # take_back <right>: switches it off again, but only if it was us who switched it on.
    take_back() {
      if recall device | grep -qx "$MAC_ID" || recall "$1" | grep -qx "$MAC_ID"; then
        [ "$(mac "$1" get)" != true ] || mac "$1" set false
        forget "$1=$MAC_ID"
      fi
    }

    # New folders go into BASE, unless the owner of the server chose another place for them before.
    choose_base() {
      current=$(api config defaults folder path get 2>/dev/null | tail -n 1)
      chosen=$(absolute "$current")
      if [ -z "$current" ] || [ "$chosen" = "$HOME" ] || [ "$current" = "$(recall folder-path | tail -n 1)" ]; then
        [ "$current" != "$BASE" ] || return 0
        [ -n "$(recall folder-path)" ] || remember "folder-path-before=$current"
        remember "folder-path=$BASE"
        api config defaults folder path set "$BASE" || fail other "Syncthing on the server didn’t accept “$BASE” as the place for new folders."
      elif [ "$chosen" != "$BASE" ]; then
        report warn "New folders already go to “$(short "$chosen")” on this server, so that’s where they’ll be kept, not in “$(short "$BASE")”."
        BASE=$chosen
      fi
    }

    setup() {
      trap tidy EXIT
      trap 'exit 1' HUP INT PIPE TERM
      step_connect
      step_install
      step_configure
      step_start
      step_pair
      report end
    }
    """#
}
