import Foundation

/// The lock Syncthing holds on its home for as long as it runs, no matter who started it.
enum HomeLock {
    /// Runs `work` while nobody else can use the home. A running daemon would overwrite an edited
    /// configuration from memory, and lose the database if that were moved from under it.
    static func whileHeld<Result>(in home: URL, _ work: () throws(EngineError) -> Result) throws(EngineError) -> Result {
        let descriptor = open(path(in: home), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .notWritable(path: home.path) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw .configurationFailed("Another copy of Syncthing is using it right now.")
        }
        return try work()
    }

    /// Whether some Syncthing has the home in use, even one whose web interface is turned off.
    static func isHeld(in home: URL) -> Bool {
        let descriptor = open(path(in: home), O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    private static func path(in home: URL) -> String { home.appending(path: "syncthing.lock").path }
}
