extension RemoteScript {
    /// The server's side of `HealthProbe`. It only reads what the system has to say about itself.
    static let health = #"""
    # Shows the app how busy this server is, again and again until the app closes the connection. Then
    # printing fails, and that ends it.
    watch_health() {
      trap 'exit 1' HUP INT PIPE TERM
      case $(uname) in
        Linux)
          look=look_at_linux
          # What the kernel counts is without the part that the graphics chip and the firmware keep for themselves. The
          # size of the memory modules can only be read by root, but systemd notes it when the system starts.
          installed=$(udevadm info --query=property --path=/sys/class/dmi/id 2>/dev/null |
            awk -F = '/^MEMORY_DEVICE_[0-9]+_SIZE=/ { size += $2 } END { if (size > 0) printf "MemInstalled: %.0f kB", size / 1024 }') ;;
        Darwin) look=look_at_macos ;;
        *) fail system "SyncBar can’t tell how busy a server with $(uname) is." ;;
      esac
      # Two looks are needed to say anything about the processor, so the second one follows soon.
      pause=0.3
      while "$look"; do
        # Not every system knows fractions.
        sleep "$pause" 2>/dev/null || sleep 1
        pause=3
      done
      fail other "This server doesn’t tell how busy it is."
    }

    # The processor comes last each time: with that, a look is complete. The app does the math.
    look_at_linux() {
      for supply in /sys/class/power_supply/*; do
        [ "$(cat "$supply/type" 2>/dev/null)" = Battery ] || continue
        # A wireless mouse has a battery, too.
        [ "$(cat "$supply/scope" 2>/dev/null)" != Device ] || continue
        charge=$(cat "$supply/capacity" 2>/dev/null) || continue
        report fact battery "$charge $(cat "$supply/status" 2>/dev/null)"
      done
      [ -r /proc/meminfo ] && [ -r /proc/stat ] || return 1
      report fact memory "$(grep -E '^(MemTotal|MemAvailable|MemFree|Buffers|Cached):' /proc/meminfo)${installed:+ $installed}"
      report fact processor "$(sed -n 's/^cpu  *//p' /proc/stat)"
    }

    look_at_macos() {
      charge=$(pmset -g batt 2>/dev/null | sed -n 's/.*InternalBattery.*[^0-9]\([0-9]*\)%; \([^;]*\);.*/\1 \2/p')
      [ -z "$charge" ] || report fact battery "$charge"
      # What Activity Monitor calls used: apps, what can’t be moved out of memory, and what is compressed.
      report fact memory "MemTotal: $(($(/usr/sbin/sysctl -n hw.memsize) / 1024)) kB MemUsed: $(vm_stat | awk '
        /page size of/ { size = $8 }
        /^(Anonymous pages|Pages wired down|Pages occupied by compressor):/ { pages += $NF }
        /^Pages purgeable:/ { pages -= $NF }
        END { printf "%d", pages * size / 1024 }') kB"
      # The first line is the average since the start, the second one is about the second after that. (`top` would
      # keep the processor busy itself.)
      idle=$(/usr/sbin/iostat -n 0 -c 2 -w 1 | awk 'END { print $3 }')
      [ -n "$idle" ] || return 1
      report fact idle "$idle"
    }
    """#
}
