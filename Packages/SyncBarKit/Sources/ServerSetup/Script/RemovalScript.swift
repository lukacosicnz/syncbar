extension RemoteScript {
    /// Undoes what the manifest lists.
    static let removal = #"""
    # Takes back what the manifest lists, latest first. Synced files are never deleted, and neither is
    # anything that was on the server before.

    step_unpair() {
      # Together with its settings, a Syncthing also lost what was changed in them.
      [ -f "$CONFIG/config.xml" ] || return 0
      report begin pair
      # Going on would mean losing track of what's left to take back.
      answers || fail other "Syncthing isn’t running on the server, so this Mac can’t be taken off its list of devices. Start it there, then try again."
      use_matching_version
      # With other Macs using the server too, only this one leaves.
      if [ -n "$OTHERS" ]; then leaving=$MAC_ID; else leaving=$(macs); fi
      for MAC_ID in $leaving; do
        # If the Mac was an introducer before, then whoever it introduced is there because the owner wanted that.
        if { recall device; recall introducer; } | grep -qx "$MAC_ID"; then forget_introduced; fi
        if recall device | grep -qx "$MAC_ID"; then
          ! api config devices list 2>/dev/null | grep -qx "$MAC_ID" || api config devices "$MAC_ID" delete
          forget "device=$MAC_ID"
        fi
        # The owner of the server had added this Mac before. It only loses the rights it got from us.
        for right in auto-accept-folders introducer; do
          recall "$right" | grep -qx "$MAC_ID" || continue
          mac "$right" set false
          forget "$right=$MAC_ID"
        done
        forget "mac=$MAC_ID"
      done
      if [ -z "$OTHERS" ] && [ -n "$(recall folder-path)" ] &&
        [ "$(api config defaults folder path get 2>/dev/null | tail -n 1)" = "$(recall folder-path | tail -n 1)" ]; then
        api config defaults folder path set "$(recall folder-path-before | head -n 1)"
      fi
      report finish pair "The server doesn’t sync with this Mac any more"
    }

    # Every Mac that was set up to use this server. If its owner had added one before, there's no `device` for it.
    # Lists from before there was `mac` at least have the rights it got.
    macs() {
      recall mac
      recall device
      recall auto-accept-folders
      recall introducer
    }

    # Other servers this one only knows through the Mac.
    forget_introduced() {
      for id in $(api config devices list 2>/dev/null); do
        [ "$(api config devices "$id" introduced-by get 2>/dev/null | tail -n 1)" != "$MAC_ID" ] || api config devices "$id" delete
      done
    }

    step_stop() {
      report begin start
      case $MANAGER in
        system | user)
          unit stop "$UNIT"
          [ -z "$(recall enabled)" ] || unit disable "$UNIT" ;;
        launchd)
          agent=$(recall agent)
          [ -z "$agent" ] || launchctl bootout "gui/$USER_ID" "$agent" 2>/dev/null || launchctl bootout "user/$USER_ID" "$agent" ;;
      esac
      seconds=0
      while [ -n "$SYNCTHING" ] && answers; do
        [ "$seconds" -ne 0 ] || api operations shutdown
        [ "$seconds" -lt 30 ] || fail other "Syncthing on the server didn’t stop."
        sleep 1
        report alive
        seconds=$((seconds + 1))
      done
      report finish start "Stopped Syncthing"
    }

    step_clean_up() {
      report begin configure
      unit_file=$(recall unit)
      if [ -n "$unit_file" ]; then
        unit disable "$UNIT"
        rm -f "$unit_file"
        unit daemon-reload
        unit reset-failed "$UNIT" 2>/dev/null
      fi
      agent=$(recall agent)
      [ -z "$agent" ] || rm -f "$agent"
      if [ -n "$(recall cron)" ]; then
        if table=$(cron_table); then
          table=$(printf '%s\n' "$table" | grep -v '# Added by SyncBar$')
          if [ -n "$table" ]; then printf '%s\n' "$table" | crontab -; else crontab -r; fi
        else
          report warn "The server’s cron jobs couldn’t be read. Delete the line that ends with “Added by SyncBar” there with “crontab -e”."
        fi
      fi
      [ -z "$(recall linger)" ] || loginctl --no-ask-password disable-linger

      # Only what Syncthing itself keeps in there. Anything else isn't ours, and stays.
      config=$(recall config)
      if [ -n "$config" ]; then
        rm -rf "$config"/index-*
        rm -f "$config"/config.xml* "$config"/*cert.pem "$config"/*key.pem "$config"/syncthing.lock "$config"/syncthing*.log \
          "$config"/audit-*.log "$config"/panic-*.log "$config"/csrftokens.txt "$config"/.syncthing.tmp.*
        rmdir "$config" || report warn "“$(short "$config")” was kept, because it has files in it that don’t belong to Syncthing."
      fi
      report finish configure "Removed the service and the settings that came with it"
    }

    step_uninstall() {
      report begin install
      binary=$(recall binary)
      [ -z "$binary" ] || rm -f "$binary" "$binary.old"
      base=$(recall folder-path | tail -n 1)
      remove_made_dirs
      if [ -n "$base" ] && [ -d "$base" ] && [ -n "$(ls -A "$base")" ]; then
        kept=". The files in $(short "$base") are still there"
      else
        kept=
      fi
      if [ -n "$binary" ]; then
        report finish install "Removed Syncthing$kept"
      else
        report finish install "Everything SyncBar added is gone$kept"
      fi
    }

    # The server may have been reinstalled and set up again since. What's here then belongs to another entry
    # in the app, which goes on using it.
    check_server() {
      [ -n "$SERVER_ID" ] || return 0
      answers || OWN_ID=$(recall own-device | tail -n 1)
      [ -z "$OWN_ID" ] || [ "$OWN_ID" = "$SERVER_ID" ] ||
        fail other "The Syncthing on this server isn’t the one you’re removing. It has been set up again since then, so nothing was changed there. Remove the server from this Mac only."
    }

    remove() {
      trap tidy EXIT
      trap 'exit 1' HUP INT PIPE TERM
      look_around
      if [ ! -f "$MANIFEST" ]; then
        report finish connect "$SYSTEM, $PROCESSOR"
        report warn "SyncBar hasn’t set up anything on this server, so there’s nothing to remove."
        report end
        return 0
      fi
      find_syncthing
      find_manager
      check_server
      UNIT=syncthing.service
      OTHERS=
      [ -z "$MAC_ID" ] || OTHERS=$(macs | grep -vx "$MAC_ID")
      report finish connect "$SYSTEM, $PROCESSOR"

      if [ -n "$OTHERS" ] || [ -z "$(recall config)" ]; then step_unpair; fi
      if [ -z "$OTHERS" ]; then
        if [ -n "$(recall config)$(recall unit)$(recall enabled)$(recall agent)$(recall cron)" ]; then
          step_stop
          step_clean_up
        fi
        step_uninstall
      fi
      report end
    }
    """#
}
