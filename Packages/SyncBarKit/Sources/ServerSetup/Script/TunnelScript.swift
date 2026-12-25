extension RemoteScript {
    /// The server's side of `RemoteDaemon`.
    static let tunnel = #"""
    # Shows the app where Syncthing's API is and how to log in to it. After that the connection is only
    # needed for the tunnel, so this waits until the app closes it.
    show_configuration() {
      trap 'exit 1' HUP INT PIPE TERM
      look_around
      [ -f "$CONFIG/config.xml" ] || fail other "Syncthing isn’t set up on this server."
      [ -r "$CONFIG/config.xml" ] || fail other "“$USER_NAME” isn’t allowed to read Syncthing’s settings on this server."
      report fact configuration below
      cat "$CONFIG/config.xml"
      echo
      report end
      cat <&3 >/dev/null
    }
    """#
}
