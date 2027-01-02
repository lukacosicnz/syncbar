"""One local or SSH request. Only Git objects and metadata ever cross this channel.
Working files are read for comparison, never created, removed, or checked out here.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import uuid

BUSY = "Git is busy or has an unfinished operation. Finish it on that device, then check again."
UNSAFE = "Use the main checkout without nested repositories, submodules, sparse files or shallow history."
WORKTREES = "Check the linked worktree registrations with git worktree list. Each worktree needs its own valid Git pointer."
OCCUPIED = "Another worktree uses this branch. Finish there or choose a different branch before switching devices."
CHANGED = "The checkout changed during the check. Stop editing on both devices and check again."
DAMAGED = "Git couldn’t verify the repository. Back it up and run git fsck --full before continuing."
INTERRUPTED = "A previous handoff was interrupted. Inspect .git/syncbar-backups and compare Git status before continuing."
OCCUPIED_DIRECTORY = "This folder already has Git data. SyncBar left it untouched. Check the existing repository or worktree."
SEED_MISMATCH = "The saved files differ. Wait for file sync and check the ignore rules. No checkout was created."

CHUNK_SIZE = 256 * 1024
HEARTBEAT_SECONDS = 10.0
RACY_NS = 2_000_000_000
REUSE_MIN_BLOB = 64 * 1024
REUSE_MIN_TOTAL = 1024 * 1024
REUSE_MAX_BLOBS = 4096
MAX_META_FRAME = 16 * 1024 * 1024
MAX_DATA_FRAME = 2 * 1024 * 1024
BACKUP_KEEP_COUNT = 25
BACKUP_MIN_AGE_SECONDS = 600
FILE_DIGEST_LIMIT = 50_000

CACHE_MAGIC = b"SBDG01\x00\x00"
CACHE_ENTRY = struct.Struct(">qQIqqqI")

ENV = {
    "PATH": "/usr/bin:/bin",
    "LC_ALL": "C",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_OPTIONAL_LOCKS": "0",
    "GIT_NO_REPLACE_OBJECTS": "1",
    "GIT_NO_LAZY_FETCH": "1",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_ALLOW_PROTOCOL": "",
}

_GIT_LOCK = threading.Lock()
_BASE_GIT = None
_VALID_REFS = set()
_REFS_LOCK = threading.Lock()
_IN_BATCH = False

_STAGE_ROW = re.compile(rb"([^\0]+\0)[^\0]*?\tflags: ([0-9a-fA-F]+)\n")
_OID_RE = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
_ZERO_LOG_RE = re.compile(rb"^(?:0{40}|0{64}) (?:0{40}|0{64}) ")


class Stop(Exception):
    pass


class WaitingForChild(Stop):
    pass


def require(ok, message=DAMAGED):
    if not ok:
        raise Stop(message)


def oid(value):
    require(isinstance(value, str) and _OID_RE.fullmatch(value))
    return value


def make_backup_id():
    ts = max(0, int(time.time())) & 0xFFFFFFFF
    return f"{ts:08x}{uuid.uuid4().hex[:24]}"


def normalize_ref(ref):
    return unicodedata.normalize("NFC", ref).casefold()


def raise_error(error):
    raise error


def base_git():
    global _BASE_GIT
    if _BASE_GIT is not None:
        return _BASE_GIT
    with _GIT_LOCK:
        if _BASE_GIT is not None:
            return _BASE_GIT
        result = subprocess.run(["/usr/bin/git", "--version"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV, timeout=30)
        require(result.returncode == 0, "Git Handoff needs Git 2.48 or newer on both devices.")
        version = re.match(r"git version (\d+)\.(\d+)", result.stdout.decode("utf-8", "replace"))
        require(version and tuple(map(int, version.groups())) >= (2, 48), "Git Handoff needs Git 2.48 or newer on both devices.")
        binary = "/usr/bin/git"
        if sys.platform == "darwin":
            # Avoid Apple's xcrun shim (~7ms extra per invocation) by resolving the actual git executable once.
            probe = subprocess.run(["/usr/bin/git", "--exec-path"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV, timeout=30)
            if probe.returncode == 0:
                candidate = os.path.join(probe.stdout.decode("utf-8", "replace").strip(), "git")
                if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                    binary = candidate
        _BASE_GIT = [
            binary,
            "-c", "core.hooksPath=" + os.devnull,
            "-c", "core.fsmonitor=false",
            "-c", "core.splitIndex=false",
            "-c", "core.untrackedCache=false",
            "-c", "submodule.recurse=false",
            "-c", "gc.auto=0",
            "-c", "maintenance.auto=false",
            "-c", "core.fsync=all",
        ]
        return _BASE_GIT


def stat_tuple(path):
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def is_clean_stat(before, after, cutoff):
    return before is not None and before == after and before[4] < cutoff and before[5] < cutoff


def durable(path, data):
    with path.open("xb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())


def sync_file(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def intent_bytes(intent):
    return b"".join(mode + b"\t" + name + b"\0" for name, mode in intent.items())


def write_frame(stream, kind, payload=b""):
    stream.write(struct.pack(">cI", kind, len(payload)))
    if payload:
        stream.write(payload)
    stream.flush()


def write_meta(stream, obj):
    write_frame(stream, b"M", json.dumps(obj, ensure_ascii=True).encode("ascii"))


def read_exact(stream, count):
    chunks = []
    remaining = count
    while remaining > 0:
        part = stream.read(remaining)
        if not part:
            return None
        chunks.append(part)
        remaining -= len(part)
    return b"".join(chunks)


def read_frame(stream):
    header = read_exact(stream, 5)
    if header is None:
        return None, b""
    kind, length = struct.unpack(">cI", header)
    if kind == b"M":
        require(length <= MAX_META_FRAME, INTERRUPTED)
    elif kind == b"D":
        require(length <= MAX_DATA_FRAME, INTERRUPTED)
    elif kind in (b"H", b"E"):
        require(length == 0, INTERRUPTED)
    else:
        raise Stop(INTERRUPTED)
    payload = read_exact(stream, length) if length else b""
    require(payload is not None, INTERRUPTED)
    return kind, payload


def digest_cache_dir(root):
    if sys.platform == "darwin":
        base = Path.home() / "Library/Caches/SyncBar/git-digests"
    else:
        xdg = os.environ.get("XDG_CACHE_HOME")
        base = (Path(xdg) if xdg else Path.home() / ".cache") / "syncbar/git-digests"
    try:
        resolved_parent = base.parent
        while not resolved_parent.exists() and resolved_parent != resolved_parent.parent:
            resolved_parent = resolved_parent.parent
        real_parent = resolved_parent.resolve(strict=True)
        if real_parent == root or root in real_parent.parents:
            return None
        base.mkdir(mode=0o700, parents=True, exist_ok=True)
        if base.is_symlink() or not base.is_dir():
            return None
        real_base = base.resolve(strict=True)
        if real_base == root or root in real_base.parents:
            return None
        return real_base
    except OSError:
        return None


def load_disk_cache(root, identity):
    directory = digest_cache_dir(root)
    if directory is None:
        return {}
    path = directory / (identity + ".v1")
    try:
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            return {}
        raw = path.read_bytes()
    except OSError:
        return {}
    if len(raw) < len(CACHE_MAGIC) or raw[:len(CACHE_MAGIC)] != CACHE_MAGIC:
        return {}
    mv = memoryview(raw)
    pos = len(CACHE_MAGIC)
    total = len(raw)
    result = {}
    entry_size = CACHE_ENTRY.size
    try:
        while pos + entry_size + 33 <= total:
            dev, ino, mode, size, mtime_ns, ctime_ns, name_len = CACHE_ENTRY.unpack_from(mv, pos)
            pos += entry_size
            if pos + 33 + name_len > total:
                return {}
            kind = bytes(mv[pos:pos + 1])
            pos += 1
            digest = bytes(mv[pos:pos + 32])
            pos += 32
            name = bytes(mv[pos:pos + name_len])
            pos += name_len
            result[name] = ((dev, ino, mode, size, mtime_ns, ctime_ns), kind, digest)
    except (struct.error, ValueError):
        return {}
    return result


def save_disk_cache(root, identity, entries):
    directory = digest_cache_dir(root)
    if directory is None:
        return
    target = directory / (identity + ".v1")
    tmp_path = None
    try:
        parts = [CACHE_MAGIC]
        pack = CACHE_ENTRY.pack
        for name, (st, kind, digest) in entries.items():
            parts.append(pack(st[0], st[1], st[2], st[3], st[4], st[5], len(name)))
            parts.append(kind)
            parts.append(digest)
            parts.append(name)
        fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=directory)
        tmp_path = Path(tmp_name)
        with os.fdopen(fd, "wb") as handle:
            handle.write(b"".join(parts))
        os.replace(tmp_path, target)
        tmp_path = None
    except OSError:
        if tmp_path is not None:
            try:
                tmp_path.unlink()
            except OSError:
                pass


def blob_hasher(expected, size):
    digest = hashlib.sha256() if len(expected) == 64 else hashlib.sha1()
    digest.update(f"blob {size}\0".encode("ascii"))
    return digest


def hash_regular_file(full_path, info, expected_blob=None):
    kind = b"X" if info.st_mode & stat.S_IXUSR else b"F"
    digest = hashlib.sha256()
    blob = blob_hasher(expected_blob, info.st_size) if expected_blob else None
    with os.fdopen(os.open(full_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
        require(os.path.samestat(info, os.fstat(file.fileno())), CHANGED)
        for chunk in iter(lambda: file.read(CHUNK_SIZE), b""):
            digest.update(chunk)
            if blob is not None:
                blob.update(chunk)
    after = os.lstat(full_path)
    require(os.path.samestat(info, after) and info.st_ctime_ns == after.st_ctime_ns, CHANGED)
    if blob is not None and blob.hexdigest() != expected_blob:
        return None
    return kind, digest.digest()


def verify_relative_parents(repo_b, rel_path, verified):
    parent = os.path.dirname(rel_path)
    if not parent or parent in verified:
        return
    missing = []
    cur = parent
    while cur and cur not in verified:
        missing.append(cur)
        cur = os.path.dirname(cur)
    for sub in reversed(missing):
        full = os.path.join(repo_b, sub)
        st = os.lstat(full)
        require(stat.S_ISDIR(st.st_mode), UNSAFE)
        verified.add(sub)


def wait_with_heartbeats(proc, out):
    while True:
        try:
            proc.wait(timeout=HEARTBEAT_SECONDS)
            return proc.returncode
        except subprocess.TimeoutExpired:
            if out is not None:
                write_frame(out, b"H")


def terminate(signum, frame):
    raise SystemExit(128 + signum)


@contextmanager
def owned_index_lock(lock):
    # Defer termination until the exclusive create has a registered cleanup.
    # A timeout during the expensive comparison must never strand index.lock.
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGHUP})
    handle = None
    try:
        handle = lock.open("xb")
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        yield handle
    finally:
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGHUP})
        if handle:
            with handle:
                if lock.exists() and os.path.samestat(os.fstat(handle.fileno()), lock.lstat()):
                    lock.unlink()
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)


def publish_directory(staged, destination):
    # Even an empty .git created after the last check must win the race.
    # Ordinary rename() can replace an empty directory on both platforms.
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin" and hasattr(libc, "renameatx_np"):
        move, exclusive = libc.renameatx_np, 0x00000004  # RENAME_EXCL
    elif sys.platform == "linux" and hasattr(libc, "renameat2"):
        move, exclusive = libc.renameat2, 1  # RENAME_NOREPLACE
    else:
        raise Stop("This system can’t safely install a new checkout. Set up the missing repository manually.")
    move.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    move.restype = ctypes.c_int
    if move(staged, b".git", destination, b".git", exclusive) != 0:
        raise Stop("Couldn’t install Git data without risking an existing checkout. Check the folder and its permissions.")
    os.fsync(destination)


def seed_location(root, token, other_shares):
    # Do not put a partially built repository in the sync folder. Linux
    # often mounts /tmp on another filesystem, where atomic moves fail.
    require(re.fullmatch(r"[0-9a-f]{32}", token), UNSAFE)
    shares = [root] + [Path(p).resolve() for p in other_shares]
    for base in (Path(tempfile.gettempdir()), Path.home() / ".cache", Path.home()):
        base = base.resolve()
        if (base.is_dir() and not any(base == p or p in base.parents for p in shares)
                and base.stat().st_dev == root.stat().st_dev and os.access(base, os.W_OK)):
            return base / ("syncbar-setup-" + token)
    raise Stop("No staging location outside the shared folder on this disk. Set up the missing checkout manually.")


def seed_fingerprint(staged):
    # The two requests are separated by a fresh source and Syncthing check.
    # Only publish the exact private directory we prepared and verified.
    digest = hashlib.sha256()
    require(staged.is_dir() and not staged.is_symlink(), CHANGED)
    for directory, dirs, files in os.walk(staged, onerror=raise_error):
        dirs.sort()
        for name in sorted(dirs + files):
            path = Path(directory) / name
            st = path.lstat()
            require(stat.S_ISDIR(st.st_mode) or (stat.S_ISREG(st.st_mode) and st.st_nlink == 1), CHANGED)
            digest.update(os.fsencode(path) + b"\0" + str((st.st_ino, st.st_mode, st.st_size, st.st_ctime_ns)).encode() + b"\0")
    return digest.hexdigest()


class RepoContext:
    def __init__(self, root, relative, repo, exclusions):
        self.root = root
        self.relative = relative
        self.relative_b = os.fsencode(relative)
        self.repo = repo
        self.repo_b = os.fsencode(repo)
        self.repo_info = None
        self.g = repo / ".git"
        self.g_info = None
        self.git_cmd = list(base_git())
        self.managed_children = {}
        self.identity = ""
        self.legacy_identity = ""
        self.ignored_names = {os.fsencode(p) for p in exclusions if not p.startswith("/")}
        self.ignored_paths = {os.fsencode(p[1:]) for p in exclusions if p.startswith("/")}
        self.ignored_prefixes = tuple(p + b"/" for p in self.ignored_paths)
        self.stamp = ""
        self.file_cache = {}
        self.disk_cache_loaded = False

    def bind_git_dir(self, git_dir):
        self.g = git_dir
        base = base_git()
        self.git_cmd = [base[0], "--git-dir=" + str(git_dir), "--work-tree=" + str(self.repo)] + base[1:]

    def bind_checkout(self):
        self.bind_git_dir(self.g)
        info = self.g_info = self.g.lstat()
        # Device numbers can change at mount time. Keep the old identifier
        # only to migrate an enrollment on the same checkout.
        self.identity = hashlib.sha256(self.repo_b + f":{info.st_ino}".encode()).hexdigest()
        self.legacy_identity = hashlib.sha256(self.repo_b + f":{info.st_dev}:{info.st_ino}".encode()).hexdigest()

    def git(self, *args, data=b"", index=None, failure=DAMAGED, output=subprocess.PIPE, absent=None,
            timeout=None, big_file=False, stdin_file=None, commit_time=None):
        env = dict(ENV)
        if index:
            env["GIT_INDEX_FILE"] = str(index)
        if commit_time is not None:
            for role in ("AUTHOR", "COMMITTER"):
                env[f"GIT_{role}_NAME"] = "SyncBar"
                env[f"GIT_{role}_EMAIL"] = "syncbar@localhost"
                env[f"GIT_{role}_DATE"] = f"{int(commit_time)} +0000"
        verifying = args[0] == "fsck"
        options = ["-c", "core.bigFileThreshold=1g"] if (verifying or big_file) else []
        if timeout is None:
            timeout = 600 if verifying else 55
        if stdin_file is not None:
            result = subprocess.run(self.git_cmd + options + list(args), stdin=stdin_file, stdout=output,
                                    stderr=subprocess.DEVNULL, cwd=self.repo, env=env, timeout=timeout)
        else:
            result = subprocess.run(self.git_cmd + options + list(args), input=data, stdout=output,
                                    stderr=subprocess.DEVNULL, cwd=self.repo, env=env, timeout=timeout)
        if result.returncode == absent:
            return None
        require(result.returncode == 0, failure)
        return result.stdout

    def text(self, *args, **kwargs):
        return self.git(*args, **kwargs).decode("utf-8").rstrip("\n")

    def branch_ref(self, branch):
        # Only literal heads. No revspecs or interpolation into shell commands.
        require(isinstance(branch, str) and branch and not branch.startswith("-")
                and not any(c.isspace() or c in '"\\' for c in branch))
        ref = "refs/heads/" + branch
        with _REFS_LOCK:
            if ref in _VALID_REFS:
                return ref
        self.git("check-ref-format", ref)
        with _REFS_LOCK:
            _VALID_REFS.add(ref)
        return ref

    def check_metadata(self, locked=False, full=False, owned_locks=()):
        require(os.path.samefile(self.repo, self.g.parent) and not self.repo.is_symlink()
                and os.path.samestat(self.repo.lstat(), self.repo_info)
                and not self.g.is_symlink() and os.path.samestat(self.g.lstat(), self.g_info), CHANGED)
        require(not os.path.lexists(self.g / "syncbar-backups/pending"), INTERRUPTED)
        # A leftover REBASE_HEAD can outlive a rebase. Git's operation directories
        # and sequencer mark active rebases, including ones in linked worktrees.
        for directory in [self.g, *self.g.glob("worktrees/*")]:
            for name in ("MERGE_HEAD", "REVERT_HEAD", "CHERRY_PICK_HEAD", "BISECT_LOG", "rebase-apply",
                         "rebase-merge", "sequencer", "HEAD.lock", "packed-refs.lock"):
                require(not os.path.lexists(directory / name), BUSY)
        require(locked or not os.path.lexists(self.g / "index.lock"), BUSY)
        require(not os.path.lexists(self.g / "shallow"), "This is a shallow checkout. Fetch its full history on both devices first.")
        for name in ("commondir", "objects/info/alternates", "info/grafts", "refs/replace"):
            require(not os.path.lexists(self.g / name), f"This checkout uses .git/{name}. Choose a full, independent checkout.")
        require(not list(self.g.glob("sharedindex.*")), "This checkout has a split Git index. Use a standard index on both devices.")
        require(not os.path.lexists(self.g / "index") or (self.g / "index").is_file(), DAMAGED)
        # Reject links to another object store, external refs or an external backup directory.
        g_str = str(self.g)
        owned_lock_set = {str(p) for p in owned_locks}
        for directory, dirs, names in os.walk(self.g, onerror=raise_error):
            for name in dirs + names:
                if name.endswith(".lock") and not (
                    (locked and directory == g_str and name == "index.lock")
                    or os.path.join(directory, name) in owned_lock_set
                ):
                    raise Stop(BUSY)
                if ".sync-conflict-" in name or name.startswith(".syncthing."):
                    raise Stop("Git contains Syncthing conflict or temporary files. Back up both checkouts and review them before enabling handoff.")
                if os.path.islink(os.path.join(directory, name)):
                    # Hooks are disabled for every Git call. Never follow links in or to this directory.
                    link = (Path(directory) / name).relative_to(self.g)
                    require(link.parts[0] == "hooks", f"Git data contains a symbolic link at .git/{link}. Check its target before using handoff.")
            if not full and directory == g_str:
                # Object directories can contain millions of files. Check them at enrollment and before writes.
                dirs[:] = [name for name in dirs if name not in ("objects", "syncbar-backups")]

    def verify_worktrees(self, branch, additional=(), occupied=None, details=None, allowed_detach=()):
        # Handoff only operates on the primary checkout. Keep other registrations,
        # even prunable ones, and never advance a branch checked out there unless
        # explicitly validated for a safe linked-worktree HEAD detach.
        entries = list(self.g.glob("worktrees/*"))
        if not entries:
            return set()
        records = self.git("worktree", "list", "--porcelain", "-z").rstrip(b"\0").split(b"\0\0")
        require(len(records) == len(entries) + 1, WORKTREES)
        active_ref = normalize_ref(self.branch_ref(branch))
        allowed_refs = {normalize_ref(self.branch_ref(name)) for name in allowed_detach}
        require(active_ref not in allowed_refs, CHANGED)
        targets = {normalize_ref(self.branch_ref(name)) for name in (branch, *additional)}
        nested = set()
        for record in records[1:]:
            fields = dict(line.partition(b" ")[::2] for line in record.split(b"\0"))
            location = Path(os.fsdecode(fields[b"worktree"]))
            require(location.is_absolute() and self.g.parent != location, WORKTREES)
            if self.g.parent in location.parents and os.path.lexists(location):
                # Some tools create linked checkouts in .claude/worktrees. Only
                # exclude an actual registered worktree with matching pointers in
                # both directions. Independent child repositories are checked separately.
                pointer = location / ".git"
                require(location.resolve() == location and pointer.is_file() and not pointer.is_symlink(), WORKTREES)
                line = os.fsdecode(pointer.read_bytes()).rstrip("\n")
                require(line.startswith("gitdir: "), WORKTREES)
                entry = (location / line[len("gitdir: "):]).resolve()
                require(entry in entries and not entry.is_symlink(), WORKTREES)
                backlink = os.fsdecode((entry / "gitdir").read_bytes()).rstrip("\n")
                require((entry / backlink).resolve() == pointer, WORKTREES)
                nested.add(os.fsencode(location.relative_to(self.g.parent)) + b"/")
            if b"branch" in fields:
                raw_ref = fields[b"branch"].decode("utf-8")
                ref = normalize_ref(raw_ref)
                require(ref not in targets or ref in allowed_refs,
                        f"Another worktree at {location} uses this branch. Finish there or choose a different branch before switching devices.")
                if occupied is not None:
                    if isinstance(occupied, dict):
                        occupied[ref] = str(location)
                    else:
                        occupied.add(ref)
                if details is not None:
                    head_raw = fields.get(b"HEAD", b"").decode("ascii", "replace").strip()
                    wt_head = head_raw if _OID_RE.fullmatch(head_raw) and not (set(head_raw) <= {"0"}) else None
                    details.setdefault(ref, []).append({
                        "location": location,
                        "path": str(location),
                        "head": wt_head,
                        "locked": b"locked" in fields,
                        "prunable": b"prunable" in fields,
                        "raw_ref": raw_ref,
                    })
            else:
                require(b"detached" in fields, WORKTREES)
        return nested

    def resolve_linked_worktree(self, location, entries):
        try:
            if (not location.is_absolute()
                    or location == self.repo or location in self.repo.parents
                    or location == self.g or self.g in location.parents
                    or not os.path.lexists(location) or location.is_symlink() or not location.is_dir()
                    or location.resolve(strict=True) != location):
                return None
            pointer = location / ".git"
            if pointer.is_symlink() or not pointer.is_file():
                return None
            line = os.fsdecode(pointer.read_bytes()).rstrip("\n")
            if not line.startswith("gitdir: "):
                return None
            entry = (location / line[len("gitdir: "):]).resolve(strict=True)
            worktrees_dir = (self.g / "worktrees").resolve(strict=True)
            if entry.is_symlink() or entry.parent != worktrees_dir or entry not in entries:
                return None
            gitdir_file = entry / "gitdir"
            if gitdir_file.is_symlink() or not gitdir_file.is_file():
                return None
            backlink = os.fsdecode(gitdir_file.read_bytes()).rstrip("\n")
            if (entry / backlink).resolve(strict=True) != pointer:
                return None
            return entry
        except (OSError, ValueError):
            return None

    def inspect_linked_worktree(self, rec, expected_ref, expected_tip, entries, owned_locks=()):
        if rec["locked"]:
            return "locked", None
        location = rec["location"]
        if rec["prunable"] or not os.path.lexists(location):
            return "prunable", None
        if not rec["head"] or not expected_tip:
            return "unborn", None
        entry = self.resolve_linked_worktree(location, entries)
        if entry is None:
            return "invalid", None
        owned_lock_set = {str(p) for p in owned_locks}
        for marker in ("MERGE_HEAD", "REVERT_HEAD", "CHERRY_PICK_HEAD", "BISECT_LOG", "rebase-apply",
                       "rebase-merge", "sequencer", "HEAD.lock", "packed-refs.lock", "index.lock"):
            candidate = entry / marker
            if os.path.lexists(candidate) and str(candidate) not in owned_lock_set:
                return "invalid", None
        base = base_git()
        wt_cmd = [base[0], "--git-dir=" + str(entry), "--work-tree=" + str(location)] + base[1:]
        try:
            sym = subprocess.run(wt_cmd + ["symbolic-ref", "--quiet", "--no-recurse", "HEAD"],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd=location, env=ENV, timeout=30)
            if sym.returncode != 0 or sym.stdout.decode("utf-8", "replace").strip() != expected_ref:
                return "invalid", None
            tip_res = subprocess.run(wt_cmd + ["rev-parse", "--quiet", "--verify", "HEAD^{commit}"],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd=location, env=ENV, timeout=30)
            if tip_res.returncode != 0 or tip_res.stdout.decode("ascii", "replace").strip() != expected_tip:
                return "invalid", None
            st = subprocess.run(
                wt_cmd + ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd=location, env=ENV, timeout=30,
            )
            if st.returncode != 0:
                return "invalid", None
            return ("clean" if st.stdout == b"" else "dirty"), entry
        except (OSError, subprocess.SubprocessError):
            return "invalid", None

    def validate_detach_worktrees(self, detach_map, old_tips, target_names, active, owned_locks=()):
        if not detach_map:
            return []
        require(isinstance(detach_map, dict), CHANGED)
        allowed = set(target_names)
        for name, expected_path in detach_map.items():
            require(isinstance(name, str) and name in allowed and name != active
                    and isinstance(expected_path, str) and expected_path
                    and old_tips.get(name), CHANGED)
            self.branch_ref(name)
        details = {}
        self.verify_worktrees(active, target_names, details=details, allowed_detach=detach_map.keys())
        entries = {p.resolve(strict=True) for p in self.g.glob("worktrees/*") if not p.is_symlink()}
        resolved = []
        for name, expected_path in sorted(detach_map.items()):
            ref = self.branch_ref(name)
            norm = normalize_ref(ref)
            recs = details.get(norm, [])
            require(len(recs) == 1 and recs[0]["path"] == expected_path, CHANGED)
            old_tip = oid(old_tips[name])
            wt_state, entry = self.inspect_linked_worktree(recs[0], ref, old_tip, entries, owned_locks=owned_locks)
            require(wt_state == "clean" and entry is not None,
                    f"Another worktree at {expected_path} is not clean or changed. Commit, stash or discard changes there before updating “{name}”.")
            resolved.append((name, ref, old_tip, recs[0]["location"], entry))
        resolved.sort(key=lambda item: str(item[4]))
        return resolved

    @contextmanager
    def prepared_worktree_detach(self, entry, old_tip, target):
        # Prepare a no-deref detached-HEAD update on a linked worktree's own gitdir
        # so it works identically on both files and reftable ref backends.
        base = base_git()
        args = [base[0], "--git-dir=" + str(entry)] + base[1:] + ["update-ref", "-m", "SyncBar worktree detach", "--stdin"]
        commands = f"start\noption no-deref\nupdate HEAD {oid(old_tip)} {oid(old_tip)}\nprepare\n".encode()
        failure = f"Git couldn’t detach the linked worktree for “{target}”. Check for locked Git references and try again."
        committed = False
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              cwd=self.repo, env=ENV) as proc:
            try:
                proc.stdin.write(commands)
                proc.stdin.flush()
                reply = b""
                expected = b"start: ok\nprepare: ok\n"
                while len(reply) < len(expected):
                    require(select.select([proc.stdout], [], [], 55)[0], failure)
                    part = os.read(proc.stdout.fileno(), len(expected) - len(reply))
                    require(part, failure)
                    reply += part
                require(reply == expected, failure)

                def commit():
                    nonlocal committed
                    result, _ = proc.communicate(b"commit\n", timeout=55)
                    require(proc.returncode == 0 and result == b"commit: ok\n", INTERRUPTED)
                    committed = True

                yield commit
            except BrokenPipeError:
                raise Stop(INTERRUPTED if committed else failure)
            finally:
                if proc.poll() is None:
                    proc.stdin.close()
                    try:
                        proc.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        proc.terminate()

    def execute_with_worktree_detaches(self, state, target_names, old_tips, detach_map, main_commands,
                                       target_label, pre_commit_check=None):
        active = state["git"]["revision"]["branch"]
        resolved = self.validate_detach_worktrees(detach_map, old_tips, target_names, active)
        main_lock = self.g / "index.lock"
        with ExitStack() as stack:
            main_handle = stack.enter_context(owned_index_lock(main_lock))
            wt_locks = []
            owned_locks = [main_lock]
            for _, _, _, _, entry in resolved:
                wt_lock = entry / "index.lock"
                wt_handle = stack.enter_context(owned_index_lock(wt_lock))
                wt_locks.append((wt_lock, wt_handle))
                owned_locks.append(wt_lock)
            require(self.inspect(locked=True, allow_disk_cache=False, owned_locks=owned_locks) == state, CHANGED)
            rechecked = self.validate_detach_worktrees(detach_map, old_tips, target_names, active, owned_locks=owned_locks)
            require([(x[0], x[4]) for x in rechecked] == [(x[0], x[4]) for x in resolved], CHANGED)
            if pre_commit_check is not None:
                pre_commit_check(owned_locks)
            with self.prepared_refs(main_commands, main_lock, main_handle, target_label):
                with ExitStack() as wt_tx_stack:
                    commits = []
                    for name, _, old_tip, _, entry in rechecked:
                        commits.append(wt_tx_stack.enter_context(self.prepared_worktree_detach(entry, old_tip, name)))
                    self.check_lock(main_lock, main_handle)
                    for wt_lock, wt_handle in wt_locks:
                        self.check_lock(wt_lock, wt_handle)
                    # Our own prepared_worktree_detach processes hold HEAD.lock in each target worktree.
                    prepared_locks = owned_locks + [entry / "HEAD.lock" for _, _, _, _, entry in rechecked]
                    final_check = self.validate_detach_worktrees(detach_map, old_tips, target_names, active, owned_locks=prepared_locks)
                    require([(x[0], x[4]) for x in final_check] == [(x[0], x[4]) for x in resolved], CHANGED)
                    self.verify_worktrees(active, target_names, allowed_detach=detach_map.keys())
                    # Commit linked worktree detaches first so no worktree can ever
                    # be left pointing at a deleted or moved branch ref.
                    for commit_wt in commits:
                        commit_wt()

    def branches(self, revision):
        heads = {}
        rows = self.text("for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)", "refs/heads")
        for row in rows.split("\n") if rows else ():
            ref, tip, kind, symbolic = row.split("\0")
            require(ref.startswith("refs/heads/") and not symbolic and kind == "commit",
                    "Check for symbolic or invalid local branches before handoff.")
            heads[ref[len("refs/heads/"):]] = oid(tip)
        require(heads.get(revision["branch"], "") == revision["commit"], CHANGED)
        return heads

    def name_conflicts(self, names):
        # A case-sensitive server may have names that collide on the Mac.
        seen = {}
        for name in sorted(names):
            key = unicodedata.normalize("NFC", name).casefold()
            if key in seen:
                yield name, seen[key]
            seen[key] = name
        for key, name in seen.items():
            parts = key.split("/")
            for i in range(1, len(parts)):
                prefix = "/".join(parts[:i])
                if prefix in seen:
                    yield name, seen[prefix]

    def check_names(self, names):
        for name, other in self.name_conflicts(names):
            raise Stop(f"Branch “{name}” clashes with “{other}”. Rename one in Git and check again.")

    def known_commits(self, tips):
        tips = sorted(set(tips))
        if not tips:
            return set()
        data = "".join(oid(tip) + "\n" for tip in tips).encode()
        types = self.git("cat-file", "--batch-check=%(objecttype)", data=data).splitlines()
        require(len(types) == len(tips))
        return {tip for tip, kind in zip(tips, types) if kind == b"commit"}

    def ahead(self, heads, other):
        # Only the device with the descendant is guaranteed to have both commits.
        changed = {name: tip for name, tip in heads.items() if name in other and tip != other[name]}
        known = self.known_commits(other[name] for name in changed)
        return [name for name, tip in changed.items() if other[name] in known
                and self.git("merge-base", "--is-ancestor", other[name], tip, absent=1) is not None]

    def agreed_surviving_tips(self, heads, other, active):
        agreed_tips = []
        seen_tips = set()
        active_tip = heads.get(active, "")
        if active_tip and active in other and other[active] == active_tip:
            agreed_tips.append(active_tip)
            seen_tips.add(active_tip)
        for name, tip in heads.items():
            if name in other and other[name] == tip and tip and tip not in seen_tips:
                agreed_tips.append(tip)
                seen_tips.add(tip)
        return agreed_tips

    def merged_absent(self, heads, other, active):
        # Return inactive local branches absent on the other peer whose tip is
        # already reachable from a surviving agreed branch (always including HEAD).
        candidates = {name for name in heads if name not in other and name != active}
        if not candidates:
            return set()
        agreed_tips = self.agreed_surviving_tips(heads, other, active)
        merged = set()
        remaining = set(candidates)
        for tip in agreed_tips:
            if not remaining:
                break
            rows = self.text("for-each-ref", "--merged=" + oid(tip), "--format=%(refname)", "refs/heads")
            for ref in rows.split("\n") if rows else ():
                if ref.startswith("refs/heads/"):
                    name = ref[len("refs/heads/"):]
                    if name in remaining:
                        merged.add(name)
                        remaining.remove(name)
        return merged

    def has_nonempty_patch(self, commit_oid):
        diff_raw = self.git("diff-tree", "--no-commit-id", "--no-ext-diff", "--no-textconv", "--no-renames",
                            "-p", "--root", oid(commit_oid))
        if not diff_raw:
            return False
        pid_out = self.git("patch-id", "--stable", data=diff_raw).decode("ascii", "replace").strip()
        pid = pid_out.split()[0] if pid_out else ""
        return bool(pid) and not (set(pid) <= {"0"})

    def patch_merged_absent(self, heads, other, active, already_merged):
        # Detect absent branches integrated into an agreed surviving branch via
        # rebase, cherry-pick, or single/multi-commit squash merge (read-only).
        candidates = [name for name in sorted(heads) if name not in other and name != active and name not in already_merged]
        if not candidates:
            return set()
        agreed_tips = self.agreed_surviving_tips(heads, other, active)
        if not agreed_tips:
            return set()
        patch_merged = set()
        log_pid_cache = {}
        for name in candidates:
            tip = oid(heads[name])
            for agreed_tip in agreed_tips:
                mb_raw = self.git("merge-base", agreed_tip, tip, absent=1)
                if mb_raw is None:
                    continue
                mb = mb_raw.decode("ascii", "replace").strip()
                if not _OID_RE.fullmatch(mb) or mb == tip:
                    continue
                ahead_count = int(self.text("rev-list", "--count", f"{mb}..{agreed_tip}"))
                if ahead_count == 0 or ahead_count > 500:
                    continue
                cherry_raw = self.text("cherry", agreed_tip, tip)
                cherry_lines = [line for line in cherry_raw.splitlines() if line.strip()]
                if cherry_lines and all(line.startswith("- ") for line in cherry_lines):
                    # git cherry matches any two empty/patchless commits (e.g. --allow-empty)
                    # on the zero patch-id. Require every matched commit to carry a real diff.
                    if all(self.has_nonempty_patch(line[2:].strip()) for line in cherry_lines):
                        patch_merged.add(name)
                        break
                if ahead_count <= 200 and int(self.text("rev-list", "--count", f"{mb}..{tip}")) > 1:
                    diff_raw = self.git("diff", "--no-ext-diff", "--no-textconv", "--no-renames", mb, tip)
                    if not diff_raw:
                        continue
                    pid_out = self.git("patch-id", "--stable", data=diff_raw).decode("ascii", "replace").strip()
                    target_pid = pid_out.split()[0] if pid_out else ""
                    if not target_pid or set(target_pid) <= {"0"}:
                        continue
                    cache_key = (mb, agreed_tip)
                    pids = log_pid_cache.get(cache_key)
                    if pids is None:
                        log_raw = self.git("log", "-p", "--no-merges", "--no-ext-diff", "--no-textconv", "--no-renames",
                                           f"{mb}..{agreed_tip}")
                        pids = {
                            line.split()[0]
                            for line in self.git("patch-id", "--stable", data=log_raw).decode("ascii", "replace").splitlines()
                            if line.strip()
                        }
                        log_pid_cache[cache_key] = pids
                    if target_pid in pids:
                        patch_merged.add(name)
                        break
        return patch_merged

    def revision(self):
        head = self.text("symbolic-ref", "--quiet", "--no-recurse", "HEAD",
                         failure="Check out a named branch on each device. Detached HEAD is unsupported.")
        require(head.startswith("refs/heads/"))
        branch = head[len("refs/heads/"):]
        require(head == self.branch_ref(branch))
        commit = self.git("rev-parse", "--quiet", "--verify", "HEAD^{commit}", absent=1)
        if commit is not None:
            return {"branch": branch, "commit": oid(commit.decode("ascii").strip())}

        # A brand-new checkout has a symbolic HEAD but no corresponding ref,
        # possibly no index, and no prior history. Never mistake a damaged ref,
        # a pruned branch or an orphan checkout for a fresh git init.
        fresh = "The branch tip is missing in an existing repository. Check its history and reflogs before handoff."
        require(self.git("show-ref", "--exists", head, absent=2) is None and not os.path.lexists(self.g / head), fresh)
        require(not self.git("for-each-ref", "--count=1", "--exclude=refs/syncbar/backups/*/index", "--format=%(refname)"), fresh)
        require(not os.path.lexists(self.g / "logs" / head), fresh)
        log = self.g / "logs/HEAD"
        if log.exists():
            # update-ref can log a zero-to-zero verification before the first commit.
            require(log.is_file(), fresh)
            with log.open("rb") as entries:
                require(all(_ZERO_LOG_RE.match(line) for line in entries), fresh)
        return {"branch": branch, "commit": ""}

    def verify_submodules(self, links):
        # The child owns its worktree, history and index. Never initialize,
        # fetch, checkout or follow a gitfile on behalf of a parent.
        for name, commit in links.items():
            expected = self.managed_children.get(name)
            require(expected and all(p and p.lower() not in (".", "..", ".git") for p in name.split("/")),
                    f"Submodule “{name}” needs its own Git Handoff and .git directory on both devices. Pair it first or turn off handoff for this parent.")
            location = self.repo / name
            child = RepoContext(self.root, str(location.relative_to(self.root)), location, [])
            message = f"Submodule “{name}” must be the enrolled checkout with its own .git directory on this device."
            require(location.is_dir() and location.resolve(strict=True) == location
                    and child.g.is_dir() and not child.g.is_symlink(), message)
            child.repo_info = location.lstat()
            child.bind_checkout()
            require(expected in (child.identity, child.legacy_identity), message)
            child.check_metadata()
            if child.git("cat-file", "-t", oid(commit), absent=128) != b"commit\n":
                raise WaitingForChild(f"Submodule “{name}” needs commit {commit[:8]} on this device. Sync that repository first.")

    def check_manifest(self, links, blobs):
        # Parse only the staged path declarations. Never use a URL, include
        # or update command from .gitmodules as an instruction.
        message = "Check that every submodule path is declared once in the staged .gitmodules file."
        manifest = blobs.get(b".gitmodules")
        require(manifest and manifest[0] in (b"100644", b"100755"), message)
        values = self.git("config", "--no-includes", "--blob", oid(manifest[1]), "-z",
                          "--get-regexp", r"^submodule\..*\.path$", failure=message)
        paths = [item.partition(b"\n")[2] for item in values.split(b"\0")[:-1]]
        require(all(paths.count(os.fsencode(name)) == 1 for name in links), message)

    def stage(self, index=None):
        # Read flags and entries together so a concurrent edit cannot associate
        # flags with the wrong path. Git prints debug fields AFTER the path's NUL.
        listing = self.git("ls-files", "-v", "--stage", "--debug", "-z", index=index)
        digest = hashlib.sha256()
        tracked = set()
        intent = {}
        blobs = {}
        links = {}
        child_paths = tuple(os.fsencode(name) + b"/" for name in self.managed_children)
        offset = 0
        length = len(listing)
        while offset < length:
            match = _STAGE_ROW.match(listing, offset)
            require(match, "Git could not verify the staging flags. Check the Git version and index on this device.")
            offset = match.end()
            entry, flag = match.groups()
            digest.update(entry)
            info, name = entry[:-1].split(b"\t", 1)
            tag, mode, blob_oid, number = info.split()
            flag_int = int(flag, 16)
            require(tag == b"H" and number == b"0" and mode in (b"100644", b"100755", b"120000", b"160000")
                    and not (flag_int & 0x40000000),
                    "Check git status for unresolved changes, sparse checkout files or files marked assume-unchanged.")
            if mode == b"160000":
                require(not (flag_int & 0x20000000), UNSAFE)
                # The gitlink contributes to the index fingerprint above, but
                # it is neither a blob nor a file for the parent to hash.
                links[name.decode("utf-8")] = oid(blob_oid.decode("ascii"))
                continue
            if child_paths:
                require(not (name + b"/").startswith(child_paths),
                        "The parent index tracks files inside another enrolled checkout. Review both projects.")
            if flag_int & 0x20000000:
                intent[name] = mode
            else:
                blobs[name] = (mode, blob_oid.decode("ascii"))
            tracked.add(name)
        # An intent entry looks like a staged empty file in ls-files --stage, but
        # write-tree omits it. Keep ordinary checkpoint hashes backward compatible.
        if intent:
            digest.update(b"\0intent\0" + intent_bytes(intent))
        return digest.hexdigest(), tracked, intent, blobs, links

    def restore_intent(self, index, encoded):
        if not encoded:
            return
        raw = base64.b64decode(encoded, validate=True)
        require(raw.endswith(b"\0"))
        # Give Git only synthetic placeholders in an isolated worktree, even if
        # the real file is missing, ignored, or has become a symlink. Never run
        # the checkout's filters, stage real content or trust remote pathspecs.
        with tempfile.TemporaryDirectory(dir=index.parent) as tmp:
            tree = Path(tmp) / "files"
            tree.mkdir()
            names = {}
            for entry in raw.split(b"\0")[:-1]:
                mode, name = entry.split(b"\t", 1)
                require(mode in (b"100644", b"100755", b"120000") and name not in names)
                require(all(p.lower() not in (b"", b".", b"..", b".git") for p in name.split(b"/")))
                (tree / os.fsdecode(name)).parent.mkdir(parents=True, exist_ok=True)
                names[name] = mode
            # All directories exist before creating any symlinks.
            for name, mode in names.items():
                path = tree / os.fsdecode(name)
                if mode == b"120000":
                    path.symlink_to(os.devnull)
                else:
                    path.touch(mode=0o755 if mode == b"100755" else 0o644, exist_ok=False)
            opts = ("-C", str(tree), "--git-dir=" + tmp + "/git", "--work-tree=" + str(tree))
            self.git(*opts, "init", "--quiet", "--template=", "--object-format=" + self.text("rev-parse", "--show-object-format"))
            self.git(*opts, "--literal-pathspecs", "-c", "core.filemode=true", "-c", "core.symlinks=true",
                     "add", "-N", "-f", "--pathspec-from-file=-", "--pathspec-file-nul",
                     data=b"".join(name + b"\0" for name in names), index=index)

    def work_digest(self, tracked, nested, index=None, cache=None, allow_disk_cache=True,
                    force_hash=False, save_cache=True, collect_map=False, match_blobs=None):
        # Compare the actual bytes, including eligible new files. No Git filters, status
        # cache, credentials, symlink targets or worktree file contents are exported.
        others = self.git("ls-files", "--others", "--exclude-standard", "-z", index=index).split(b"\0")[:-1]
        entries = []
        stamp = hashlib.sha256()
        parents = set()
        repo_b = self.repo_b
        rel_b = self.relative_b
        ignored_names = self.ignored_names
        ignored_paths = self.ignored_paths
        ignored_prefixes = self.ignored_prefixes
        nested_prefixes = tuple(nested) if nested else ()
        nested_exact = {p[:-1] for p in nested} if nested else set()

        for path in sorted(tracked.union(set(others) - nested)):
            if nested:
                require(path not in nested_exact and not path.startswith(nested_prefixes),
                        "A file in the main checkout overlaps a linked worktree. Move the worktree outside the checkout first.")
            require(b".sync-conflict-" not in path, "Resolve the working file conflicts before switching devices.")
            if not self.relative and path.split(b"/", 1)[0].lower() in (b".stfolder", b".stignore", b".stversions"):
                require(path not in tracked, "Remove Syncthing control files from Git before using handoff.")
                continue
            full = os.path.join(repo_b, path)
            if path not in tracked:
                if os.path.basename(path) == b".DS_Store":
                    continue
                if ignored_names and any(p in ignored_names for p in path.split(b"/")):
                    continue
                if ignored_paths:
                    relative = os.path.join(rel_b, path) if rel_b else path
                    if relative in ignored_paths or relative.startswith(ignored_prefixes):
                        continue
                # Independent nested checkouts are inspected separately, even
                # before their parent first stages a gitlink.
                if path.endswith(b"/"):
                    child_git = os.path.join(full, b".git")
                    if os.path.isdir(child_git) and not os.path.islink(child_git):
                        continue
            require(not path.endswith(b"/") and b".git" not in path.lower().split(b"/"),
                    f"Nested repository at {os.fsdecode(path)}. Keep independent repositories outside this checkout.")
            require(all(part not in (b"", b".", b"..") for part in path.split(b"/")))
            try:
                info = os.lstat(full)
            except (FileNotFoundError, NotADirectoryError):
                continue
            verify_relative_parents(repo_b, path, parents)
            st = (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            stamp.update(path + b"\0" + str(st).encode() + b"\0")
            entries.append((path, full, info, st))

        # A merge needs a stronger proof than equal files on two devices. Every
        # eligible path must already have the exact mode and bytes of a Git blob
        # in the proposed tree. Don't run clean filters or stage working bytes.
        if match_blobs is not None:
            force_hash = True
            if len(entries) != len(match_blobs):
                return None
            for path, _, info, _ in entries:
                mode = b"120000" if stat.S_ISLNK(info.st_mode) else b"100755" if info.st_mode & stat.S_IXUSR else b"100644"
                if path not in match_blobs or match_blobs[path][0] != mode:
                    return None

        self.stamp = stamp.hexdigest()
        # Whole-repo fast path when nothing in the working tree changed since the last poll.
        if cache and not force_hash and not collect_map and cache.get("stamp") == self.stamp:
            return cache["files"]

        if allow_disk_cache and not force_hash and not self.disk_cache_loaded and self.identity:
            self.disk_cache_loaded = True
            loaded = load_disk_cache(self.root, self.identity)
            if loaded:
                # Keep any already-computed in-process hashes ahead of disk cache.
                loaded.update(self.file_cache)
                self.file_cache = loaded

        safe_cutoff = time.time_ns() - RACY_NS
        resolved = [None] * len(entries)
        to_hash = []
        hash_bytes = 0
        file_cache = self.file_cache

        for idx, (path, full, info, st) in enumerate(entries):
            if stat.S_ISLNK(info.st_mode):
                target = os.readlink(full)
                if match_blobs is not None:
                    expected = match_blobs[path][1]
                    blob = blob_hasher(expected, len(target))
                    blob.update(target)
                    if blob.hexdigest() != expected:
                        return None
                digest = hashlib.sha256(target).digest()
                after = os.lstat(full)
                require(os.path.samestat(info, after) and info.st_ctime_ns == after.st_ctime_ns, CHANGED)
                resolved[idx] = (b"L", digest)
            else:
                require(stat.S_ISREG(info.st_mode), UNSAFE)
                cached = None if force_hash else file_cache.get(path)
                if (cached is not None and cached[0] == st
                        and info.st_mtime_ns < safe_cutoff and info.st_ctime_ns < safe_cutoff):
                    resolved[idx] = (cached[1], cached[2])
                else:
                    to_hash.append((idx, path, full, info, st))
                    hash_bytes += info.st_size

        dirty = False
        if to_hash:
            def hash_entry(item):
                expected = match_blobs[item[1]][1] if match_blobs is not None else None
                return hash_regular_file(item[2], item[3], expected)

            if len(to_hash) >= 4 and hash_bytes >= 1024 * 1024:
                workers = min(4 if _IN_BATCH else 8, os.cpu_count() or 4, len(to_hash))
                with ThreadPoolExecutor(max_workers=workers) as pool:
                    hashed = list(pool.map(hash_entry, to_hash))
            else:
                hashed = [hash_entry(item) for item in to_hash]
            if None in hashed:
                return None
            for (idx, path, _, _, st), (kind, digest) in zip(to_hash, hashed):
                resolved[idx] = (kind, digest)
                file_cache[path] = (st, kind, digest)
                dirty = True

        result = hashlib.sha256()
        current_regular = {}
        for (path, _, info, st), (kind, digest) in zip(entries, resolved):
            result.update(path + b"\0" + kind + digest)
            if kind != b"L":
                current_regular[path] = (st, kind, digest)

        if save_cache and self.identity and index is None and (dirty or len(current_regular) < len(file_cache)):
            if current_regular:
                save_disk_cache(self.root, self.identity, current_regular)
            self.file_cache = current_regular

        if collect_map:
            digests = {}
            truncated = False
            last_path = None
            for (path, _, _, _), (kind, digest) in zip(entries, resolved):
                if len(digests) >= FILE_DIGEST_LIMIT:
                    truncated = True
                    break
                b64 = base64.b64encode(path).decode("ascii")
                digests[b64] = kind.decode("ascii") + ":" + digest[:8].hex()
                last_path = b64
            return result.hexdigest(), digests, truncated, last_path
        return result.hexdigest()

    def inspect(self, locked=False, full=False, cache=None, force_hash=False, allow_disk_cache=True, collect_map=False, owned_locks=()):
        self.check_metadata(locked, full, owned_locks=owned_locks)
        cutoff = time.time_ns() - RACY_NS
        reftable = os.path.lexists(self.g / "reftable")
        head_before = stat_tuple(self.g / "HEAD")
        packed_before = stat_tuple(self.g / "packed-refs")
        before = self.revision()
        branches = self.branches(before)
        self.check_names(branches)
        ref_path = (self.g / "refs/heads" / before["branch"]) if before["commit"] else None
        ref_before = stat_tuple(ref_path) if ref_path else None
        idx_before = stat_tuple(self.g / "index")
        require(not before["commit"] or (idx_before is not None and stat.S_ISREG(idx_before[2])),
                "The checkout has no Git index. Check it first.")
        nested = self.verify_worktrees(before["branch"])
        fingerprint, tracked, _, blobs, links = self.stage()
        if links:
            self.verify_submodules(links)
            self.check_manifest(links, blobs)
        work_result = self.work_digest(tracked, nested, cache=cache, allow_disk_cache=allow_disk_cache,
                                       force_hash=force_hash, save_cache=True, collect_map=collect_map)
        if collect_map:
            files, digests, truncated, last_path = work_result
        else:
            files = work_result
        idx_after = stat_tuple(self.g / "index")
        require(not before["commit"] or (idx_after is not None and stat.S_ISREG(idx_after[2])), CHANGED)

        rev_clean = (not full and not reftable and bool(before["commit"])
                     and is_clean_stat(head_before, stat_tuple(self.g / "HEAD"), cutoff)
                     and (packed_before == stat_tuple(self.g / "packed-refs")
                          and (packed_before is None or (packed_before[4] < cutoff and packed_before[5] < cutoff)))
                     and (ref_before == stat_tuple(ref_path)
                          and (ref_before is None or (ref_before[4] < cutoff and ref_before[5] < cutoff))))
        if not rev_clean:
            require(self.revision() == before, CHANGED)
        require(self.branches(before) == branches, CHANGED)
        idx_clean = (not full and is_clean_stat(idx_before, idx_after, cutoff))
        if not idx_clean:
            require(self.stage()[0] == fingerprint, CHANGED)
        state = {
            "identity": self.identity,
            "legacyIdentity": self.legacy_identity,
            "git": {"revision": before, "index": fingerprint},
            "branches": branches,
            **({"submodules": links} if links else {}),
            "files": files,
        }
        if collect_map:
            return state, digests, truncated, last_path
        return state

    def tree_from_index(self, directory):
        # write-tree may refresh the index. Give it a copy even for a read-only export.
        index = directory / "original"
        if not (self.g / "index").is_file():
            require(not self.revision()["commit"], CHANGED)
            # read-tree --empty can cache a virtual empty tree. A backup ref
            # must point at an actual object, even for a missing initial index.
            return oid(self.text("hash-object", "-t", "tree", "-w", "--stdin"))
        shutil.copyfile(self.g / "index", index)
        return oid(self.text("write-tree", index=index))

    def check_lock(self, lock, handle):
        require(os.path.samefile(self.repo, self.g.parent) and not self.repo.is_symlink()
                and os.path.samestat(self.repo.lstat(), self.repo_info)
                and not self.g.is_symlink() and os.path.samestat(self.g.lstat(), self.g_info)
                and os.path.samestat(lock.lstat(), os.fstat(handle.fileno())), INTERRUPTED)

    def check_branch_updates(self, request, state, owned_locks=()):
        incoming, updates = request["incoming"], request["branchUpdates"]
        require(updates and incoming["git"] == state["git"] and incoming["files"] == state["files"], CHANGED)
        active = state["git"]["revision"]["branch"]
        require(active not in updates, CHANGED)
        self.check_names(set(state["branches"]) | set(updates))
        detach_map = request.get("detachWorktrees") or {}
        if detach_map:
            old_tips = {name: state["branches"].get(name) for name in updates}
            self.validate_detach_worktrees(detach_map, old_tips, updates, active, owned_locks=owned_locks)
        self.verify_worktrees(active, updates, allowed_detach=detach_map.keys())
        if "reviewedTip" in request:
            require(len(updates) == 1 and state["branches"].get(next(iter(updates))) == oid(request["reviewedTip"]), CHANGED)
        for name, tip in updates.items():
            self.branch_ref(name)
            require(incoming["branches"].get(name) == oid(tip), CHANGED)

    def apply_branches(self, request, state):
        # No index replacement or checkout. Hold the index lock against switches
        # and verify HEAD and every old tip in one no-deref ref transaction.
        updates = request["branchUpdates"]
        detach_map = request.get("detachWorktrees") or {}
        active = self.branch_ref(state["git"]["revision"]["branch"])
        backup_id = make_backup_id()
        backup = "refs/syncbar/backups/" + backup_id

        def build_commands(prepare_only=False):
            commands = ["start", "option no-deref", f"symref-verify HEAD {active}"]
            for name, tip in updates.items():
                ref = self.branch_ref(name)
                old = state["branches"].get(name)
                if old:
                    if request.get("reviewedTip") != old:
                        self.git("merge-base", "--is-ancestor", old, tip,
                                 failure=f"Branch “{name}” has different history on this device. Review it in Git.")
                    commands.append(f"create {backup}/branches/{name} {old}")
                    commands.extend(["option no-deref", f"update {ref} {tip} {old}"])
                else:
                    commands.extend(["option no-deref", f"create {ref} {tip}"])
            commands.append("prepare")
            if not prepare_only:
                commands.append("commit")
            return ("\n".join(commands) + "\n").encode()

        if detach_map:
            self.check_branch_updates(request, state)
            require(self.known_commits(updates.values()) == set(updates.values()))
            old_tips = {name: state["branches"].get(name) for name in updates}
            main_commands = build_commands(prepare_only=True)

            def verify_under_locks(owned_locks):
                self.check_branch_updates(request, state, owned_locks=owned_locks)
                require(self.known_commits(updates.values()) == set(updates.values()))

            self.execute_with_worktree_detaches(
                state, updates, old_tips, detach_map, main_commands,
                next(iter(updates)), pre_commit_check=verify_under_locks,
            )
        else:
            lock = self.g / "index.lock"
            with owned_index_lock(lock) as handle:
                require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
                self.check_branch_updates(request, state)
                require(self.known_commits(updates.values()) == set(updates.values()))
                commands_data = build_commands(prepare_only=False)
                self.check_lock(lock, handle)
                self.verify_worktrees(state["git"]["revision"]["branch"], updates)
                self.git("update-ref", "-m", "SyncBar branch handoff", "--stdin",
                         data=commands_data,
                         failure="Couldn’t update local branches. Check for changed, locked or conflicting refs.")
        self.prune_backups(keep_ids={backup_id})
        return {"state": self.inspect(allow_disk_cache=False)}

    def delete_branch(self, request, state):
        # Atomically back up and CAS-delete one user-approved inactive branch.
        # Holds index.lock so HEAD cannot switch onto this branch concurrently.
        name = request["deleteBranch"]
        old = oid(request["reviewedTip"])
        incoming = request["incoming"]
        detach_wt = request.get("detachWorktree")
        remove_wt = request.get("removeWorktree")
        require(not (detach_wt and remove_wt), CHANGED)
        require(incoming["git"] == state["git"] and incoming["files"] == state["files"], CHANGED)
        require(name not in incoming["branches"], CHANGED)
        active = state["git"]["revision"]["branch"]
        require(name != active, CHANGED)
        ref = self.branch_ref(name)
        require(state["branches"].get(name) == old, CHANGED)
        active_ref = self.branch_ref(active)
        backup_id = make_backup_id()
        backup = "refs/syncbar/backups/" + backup_id + "/branches/" + name

        if remove_wt:
            resolved = self.validate_detach_worktrees({name: remove_wt}, {name: old}, [name], active)
            require(len(resolved) == 1, CHANGED)
            _, _, _, location, _ = resolved[0]
            # Never pass --force: Git itself refuses if the worktree became dirty.
            self.git("worktree", "remove", "--", str(location),
                     failure=f"Couldn’t remove the linked worktree at {remove_wt}. Make sure it has no uncommitted or untracked changes and try again.")
            require(self.inspect(allow_disk_cache=False) == state, CHANGED)

        if detach_wt:
            commands = "\n".join([
                "start",
                "option no-deref",
                f"symref-verify HEAD {active_ref}",
                f"create {backup} {old}",
                "option no-deref",
                f"delete {ref} {old}",
                "prepare",
            ]) + "\n"
            self.execute_with_worktree_detaches(
                state, [name], {name: old}, {name: detach_wt}, commands.encode(), name,
            )
        else:
            self.verify_worktrees(active, [name])
            lock = self.g / "index.lock"
            with owned_index_lock(lock) as handle:
                require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
                self.verify_worktrees(active, [name])
                commands = [
                    "start",
                    "option no-deref",
                    f"symref-verify HEAD {active_ref}",
                    f"create {backup} {old}",
                    "option no-deref",
                    f"delete {ref} {old}",
                    "prepare",
                    "commit",
                ]
                self.check_lock(lock, handle)
                self.verify_worktrees(active, [name])
                self.git("update-ref", "-m", "SyncBar branch deletion", "--stdin",
                         data=("\n".join(commands) + "\n").encode(),
                         failure="Couldn’t delete the local branch. Check for changed, locked or conflicting refs.")
        self.prune_backups(keep_ids={backup_id})
        return {"state": self.inspect(allow_disk_cache=False)}

    def delete_merged_branches(self, request, state):
        # Atomically back up and CAS-delete inactive merged (ancestor or patch-equivalent)
        # branches already removed on the other peer, optionally detaching clean linked
        # worktrees first so they remain valid detached checkouts without touching files.
        deletions = request["deleteBranches"]
        detach_map = request.get("detachWorktrees") or {}
        incoming = request["incoming"]
        require(isinstance(deletions, dict) and deletions
                and incoming["git"] == state["git"] and incoming["files"] == state["files"], CHANGED)
        active = state["git"]["revision"]["branch"]
        active_ref = self.branch_ref(active)
        validated = {}
        old_tips = {}
        for name, tip in deletions.items():
            require(name != active and name not in incoming["branches"], CHANGED)
            ref = self.branch_ref(name)
            old = oid(tip)
            require(state["branches"].get(name) == old, CHANGED)
            validated[name] = (ref, old)
            old_tips[name] = old
        backup_id = make_backup_id()

        def verify_merged():
            merged = self.merged_absent(state["branches"], incoming["branches"], active)
            if set(validated).issubset(merged):
                return
            patch_merged = self.patch_merged_absent(state["branches"], incoming["branches"], active, merged)
            require(set(validated).issubset(merged | patch_merged), CHANGED)

        def build_commands(prepare_only=False):
            commands = ["start", "option no-deref", f"symref-verify HEAD {active_ref}"]
            for name in sorted(validated):
                ref, old = validated[name]
                backup = "refs/syncbar/backups/" + backup_id + "/branches/" + name
                commands.append(f"create {backup} {old}")
                commands.extend(["option no-deref", f"delete {ref} {old}"])
            commands.append("prepare")
            if not prepare_only:
                commands.append("commit")
            return ("\n".join(commands) + "\n").encode()

        if detach_map:
            self.validate_detach_worktrees(detach_map, old_tips, validated, active)
            verify_merged()
            main_commands = build_commands(prepare_only=True)
            self.execute_with_worktree_detaches(
                state, validated, old_tips, detach_map, main_commands,
                next(iter(sorted(validated))), pre_commit_check=lambda _: verify_merged(),
            )
        else:
            self.verify_worktrees(active, validated)
            lock = self.g / "index.lock"
            with owned_index_lock(lock) as handle:
                require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
                self.verify_worktrees(active, validated)
                verify_merged()
                commands_data = build_commands(prepare_only=False)
                self.check_lock(lock, handle)
                self.verify_worktrees(active, validated)
                self.git("update-ref", "-m", "SyncBar merged branch deletion", "--stdin",
                         data=commands_data,
                         failure="Couldn’t delete merged local branches. Check for changed, locked or conflicting refs.")
        self.prune_backups(keep_ids={backup_id})
        return {"state": self.inspect(allow_disk_cache=False)}

    def prune_backups(self, keep_ids=()):
        # Best-effort cleanup of old SyncBar backup refs and directories.
        # Acquires index.lock non-blockingly to serialize against concurrent writers,
        # never runs while a pending journal exists, never dereferences symrefs,
        # never removes unconsumed stage delivery receipts or recent backups, and
        # retains at least BACKUP_KEEP_COUNT newest backup groups.
        try:
            backups = self.g / "syncbar-backups"
            if os.path.lexists(backups / "pending"):
                return
            lock = self.g / "index.lock"
            with owned_index_lock(lock):
                if os.path.lexists(backups / "pending"):
                    return
                now = time.time()
                keep_set = {bid for bid in keep_ids if isinstance(bid, str)}
                groups = {}

                def entry_for(bid):
                    item = groups.get(bid)
                    if item is None:
                        item = {"ts": None, "dir": None, "refs": [], "protected": bid in keep_set}
                        groups[bid] = item
                    return item

                if backups.is_dir() and not backups.is_symlink():
                    for child in backups.iterdir():
                        bid = child.name
                        if not re.fullmatch(r"[0-9a-f]{32}", bid):
                            continue
                        if child.is_symlink() or not child.is_dir():
                            continue
                        item = entry_for(bid)
                        item["dir"] = child
                        if os.path.lexists(child / "delivered") and not os.path.lexists(child / "consumed"):
                            item["protected"] = True
                        mtimes = []
                        for candidate in (child, child / "state.json", child / "delivered", child / "consumed"):
                            st = stat_tuple(candidate)
                            if st is not None:
                                mtimes.append(st[4] / 1e9)
                        if mtimes:
                            ts = max(mtimes)
                            item["ts"] = ts if item["ts"] is None else max(item["ts"], ts)

                raw_rows = self.git("for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)", "refs/syncbar/backups")
                for row in raw_rows.splitlines():
                    row_parts = row.split(b"\0")
                    if len(row_parts) != 3:
                        continue
                    ref_b, tip_b, symref_b = row_parts
                    # Never touch or dereference symbolic refs under refs/syncbar/backups.
                    if symref_b:
                        continue
                    ref_parts = ref_b.split(b"/")
                    if len(ref_parts) < 4 or ref_parts[:3] != [b"refs", b"syncbar", b"backups"]:
                        continue
                    try:
                        bid = ref_parts[3].decode("ascii")
                    except UnicodeDecodeError:
                        continue
                    if not re.fullmatch(r"[0-9a-f]{32}", bid):
                        continue
                    item = entry_for(bid)
                    item["refs"].append((ref_b, tip_b))
                    st = stat_tuple(os.path.join(os.fsencode(self.g), ref_b))
                    if st is not None:
                        ts = st[4] / 1e9
                        item["ts"] = ts if item["ts"] is None else max(item["ts"], ts)

                if len(groups) <= BACKUP_KEEP_COUNT:
                    return

                scored = []
                for bid, item in groups.items():
                    ts = item["ts"]
                    if ts is None:
                        prefix_ts = int(bid[:8], 16)
                        ts = float(prefix_ts) if 1_700_000_000 <= prefix_ts <= now + 300 else 0.0
                    if now - ts < BACKUP_MIN_AGE_SECONDS:
                        item["protected"] = True
                    scored.append((ts, bid, item))

                scored.sort(key=lambda row: (row[0], row[1]), reverse=True)
                to_remove = [
                    (bid, item)
                    for idx, (_, bid, item) in enumerate(scored)
                    if idx >= BACKUP_KEEP_COUNT and not item["protected"]
                ]
                if not to_remove or os.path.lexists(backups / "pending"):
                    return

                cmd_parts = [b"start\0"]
                has_refs = False
                for _, item in to_remove:
                    for ref_b, tip_b in item["refs"]:
                        cmd_parts.append(b"delete " + ref_b + b"\0" + tip_b + b"\0")
                        has_refs = True
                if has_refs:
                    cmd_parts.extend([b"prepare\0", b"commit\0"])
                    self.git("update-ref", "--no-deref", "-m", "SyncBar backup pruning", "--stdin", "-z",
                             data=b"".join(cmd_parts))

                for _, item in to_remove:
                    folder = item["dir"]
                    if folder is None or folder.is_symlink() or not folder.is_dir():
                        continue
                    if os.path.lexists(folder / "delivered") and not os.path.lexists(folder / "consumed"):
                        continue
                    shutil.rmtree(folder, ignore_errors=True)
        except Exception:
            return

    def check_target(self, request, state):
        if "branchUpdates" in request:
            return self.check_branch_updates(request, state)
        self.verify_submodules(request["incoming"].get("submodules", {}))
        old = state["git"]["revision"]
        new = request["incoming"]["git"]["revision"]
        self.verify_worktrees(new["branch"])
        old_ref, new_ref = self.branch_ref(old["branch"]), self.branch_ref(new["branch"])
        heads = state["branches"]
        self.check_names(set(heads) | {new["branch"]})
        if not old["commit"] or not new["commit"]:
            require(not old["commit"] and old_ref == new_ref and request.get("baseline") == state["git"],
                    "Only the same new branch can receive staging or its first commit. Compare both repositories first.")
        if request.get("baseline") is not None:
            require(request["baseline"] == state["git"], CHANGED)
        if request.get("reviewedCheckout") is not None:
            require(request["reviewedCheckout"] == state["git"], CHANGED)
        return old_ref, new_ref, heads.get(new["branch"])

    def committed_index(self, tip, parent, fingerprint):
        # A merge, an empty intent-to-add entry or a later staged edit cannot
        # complete this handoff, even if the working files happen to match.
        if self.text("rev-list", "--parents", "-1", oid(tip)).split() != [tip, oid(parent)]:
            return False
        return self.clean_index(tip, fingerprint)

    def clean_index(self, tip, fingerprint):
        current, _, intent, _, _ = self.stage()
        return (current == fingerprint and not intent and
                self.git("diff-index", "--cached", "--ignore-submodules=none", "--quiet", "--no-ext-diff",
                         tip, "--", absent=1) is not None)

    def merge_check(self, request, state):
        # Check each side before exchanging objects. Neither a rewind nor a
        # possible fast-forward is permission to create a merge commit.
        incoming = request["incoming"]
        here, there = state["git"]["revision"], incoming["git"]["revision"]
        branch = here["branch"]
        tip, other, base = oid(here["commit"]), oid(there["commit"]), oid(request["base"])
        if (branch != there["branch"] or len({tip, other, base}) != 3
                or state["files"] != incoming["files"] or state.get("submodules") or incoming.get("submodules")
                or not self.clean_index(tip, state["git"]["index"])):
            return {"ok": False}
        known = self.known_commits([base, other])
        if (base not in known or self.git("merge-base", "--is-ancestor", base, tip, absent=1) is None
                or (other in known and self.git("merge-base", "--is-ancestor", other, tip, absent=1) is not None)):
            return {"ok": False}
        return {"ok": True, "have": sorted(known), "stamp": self.merge_stamp(branch),
                "fingerprint": self.stamp}

    def merge_stamp(self, branch):
        stamp = self.delivery_stamp(branch)
        return hashlib.sha256(stamp).hexdigest() if stamp is not None else None

    def prepare_merge(self, request, state):
        # Both peers build the same commit independently. Until both agree,
        # only unreachable Git objects may be written, never a ref or live index.
        left, right = map(oid, request["mergeParents"])
        require({left, right} == {state["git"]["revision"]["commit"],
                                  request["incoming"]["git"]["revision"]["commit"]}, CHANGED)
        bases = self.text("merge-base", "--all", left, right).splitlines()
        if (len(bases) != 1 or bases[0] in (left, right)
                or self.git("merge-base", "--is-ancestor", oid(request["base"]), oid(bases[0]), absent=1) is None):
            return {}

        def changed(tip):
            paths = self.git("diff-tree", "--no-commit-id", "--no-renames", "--name-only", "-r", "-z", bases[0], tip)
            return set(paths.split(b"\0")[:-1])

        a, b = changed(left), changed(right)
        if not a or not b or not a.isdisjoint(b):
            return {}
        with tempfile.TemporaryDirectory(dir=self.g, prefix=".syncbar-merge-") as directory:
            index = Path(directory) / "candidate"
            # Only a trivial three-tree merge. Never run merge drivers, resolve
            # conflicts, or allow Git to update a working file.
            if self.git("read-tree", "--trivial", "-i", "-m", bases[0], left, right,
                        index=index, absent=128) is None or self.git("ls-files", "-u", "-z", index=index):
                return {}
            fingerprint, tracked, _, blobs, links = self.stage(index)
            nested = self.verify_worktrees(state["git"]["revision"]["branch"])
            if links or self.work_digest(tracked, nested, index=index, save_cache=False,
                                         match_blobs=blobs) != state["files"]:
                return {}
            tree = oid(self.text("write-tree", index=index))
        tip = oid(self.text("commit-tree", "--no-gpg-sign", tree, "-p", left, "-p", right,
                            "-m", "Merge independent changes from both devices with SyncBar",
                            commit_time=request["mergeTime"]))
        branch = state["git"]["revision"]["branch"]
        return {"merge": {"git": {"revision": {"branch": branch, "commit": tip}, "index": fingerprint},
                          "tree": tree}}

    def file_digest(self, path):
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                return None
            digest = hashlib.sha256()
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
                if not os.path.samestat(st, os.fstat(handle.fileno())):
                    return None
                for chunk in iter(lambda: handle.read(CHUNK_SIZE), b""):
                    digest.update(chunk)
            after = os.lstat(path)
            if not (os.path.samestat(st, after) and st.st_ctime_ns == after.st_ctime_ns):
                return None
            return [st.st_size, digest.hexdigest()]
        except OSError:
            return None

    def delivery_stamp(self, branch):
        # A soft reset can return to exactly the previous commit and index.
        # Pin HEAD, the resolved branch tip and both reflogs so unrelated
        # packed-refs rewrites (prune_backups, git fetch) and index stat-cache
        # refreshes (git status) never invalidate a live receipt, while any
        # local ref movement (including commit + reset --soft ABA) always does.
        if os.path.lexists(self.g / "reftable"):
            return None
        log_cfg = self.git("config", "--get", "core.logAllRefUpdates", absent=1)
        if log_cfg is not None and log_cfg.strip().lower() in (b"false", b"no", b"off", b"0", b"never"):
            return None
        ref = self.branch_ref(branch)
        head_path = self.g / "HEAD"
        try:
            st = head_path.lstat()
            if not stat.S_ISREG(st.st_mode):
                return None
            head_text = head_path.read_bytes().decode("utf-8").strip()
        except (OSError, UnicodeDecodeError):
            return None
        if head_text != "ref: " + ref:
            return None
        tip = self.git("rev-parse", "--quiet", "--verify", ref + "^{commit}", absent=1)
        if tip is None:
            return None
        head_log = self.file_digest(self.g / "logs/HEAD")
        branch_log = self.file_digest(self.g / "logs" / ref)
        if head_log is None or branch_log is None:
            return None
        payload = {
            "v": 2,
            "head": head_text,
            "branchOid": oid(tip.decode("ascii").strip()),
            "headLog": head_log,
            "branchLog": branch_log,
        }
        return json.dumps(payload, sort_keys=True).encode("ascii")

    def delivery_stamp_matches(self, raw_saved, branch):
        current = self.delivery_stamp(branch)
        if current is None:
            return False
        if raw_saved == current:
            return True
        # Legacy v1 receipts stored [HEAD, ref, packed-refs, logs/HEAD, logs/ref, index]
        # stat tuples. Ignore packed-refs and index (which prune_backups and git status
        # rewrite without moving the branch) while still requiring exact matches on
        # HEAD, the branch ref if it was loose, and both reflog files.
        try:
            saved = json.loads(raw_saved)
        except (ValueError, UnicodeDecodeError):
            return False
        if not (isinstance(saved, list) and len(saved) == 6):
            return False
        if saved[0] is None or saved[3] is None or saved[4] is None:
            return False
        ref = self.branch_ref(branch)
        checks = [(0, "HEAD"), (3, "logs/HEAD"), (4, "logs/" + ref)]
        if saved[1] is not None:
            checks.append((1, ref))
        for idx, rel in checks:
            cur_st = stat_tuple(self.g / rel)
            if cur_st is None or list(cur_st) != saved[idx]:
                return False
        return True

    def delivery_matches(self, request, state, *, require_same_index=False):
        delivery = request["delivery"]
        token = delivery["id"]
        if not re.fullmatch("[0-9a-f]{32}", token) or os.path.lexists(self.g / "reftable"):
            return False
        folder = self.g / "syncbar-backups" / token
        incoming = request["incoming"]
        try:
            if folder.resolve(strict=True) != folder or os.path.lexists(folder / "consumed"):
                return False
            for name in ("state.json", "delivered"):
                if not stat.S_ISREG((folder / name).lstat().st_mode):
                    return False
            saved = json.loads((folder / "state.json").read_bytes())
            before, staged = saved["before"], saved["incoming"]
            if require_same_index:
                if state["files"] != incoming["files"] or state["git"]["index"] != incoming["git"]["index"]:
                    return False
            return (saved["backupRef"] == "refs/syncbar/backups/" + token and
                    before["identity"] == state["identity"] and staged["identity"] == incoming["identity"] and
                    before["git"] == delivery["before"] and staged["git"] == state["git"] == delivery["staged"] and
                    before["git"]["revision"] == state["git"]["revision"] and
                    incoming["git"]["revision"]["branch"] == state["git"]["revision"]["branch"] and
                    before["git"]["index"] != state["git"]["index"] and
                    self.delivery_stamp_matches((folder / "delivered").read_bytes(), state["git"]["revision"]["branch"]))
        except (OSError, ValueError, KeyError, TypeError):
            return False

    def advance_commit(self, request, state):
        # Advance only the ref. Keep the index, including its on-disk flags,
        # byte-for-byte intact. Both tips are pinned by the transfer request.
        incoming = request["incoming"]
        old, new = state["git"]["revision"], incoming["git"]["revision"]
        branch = old["branch"]
        ref = self.branch_ref(branch)
        tip, parent = oid(new["commit"]), oid(old["commit"])
        require(branch == new["branch"] and state["git"]["index"] == incoming["git"]["index"]
                and state["files"] == incoming["files"] and "baseline" not in request, CHANGED)
        lock = self.g / "index.lock"
        backup_id = make_backup_id()
        with owned_index_lock(lock) as handle:
            require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
            require(self.committed_index(tip, parent, state["git"]["index"]), CHANGED)
            backup = "refs/syncbar/backups/" + backup_id + "/branches/" + branch
            commands = ["start", f"create {backup} {parent}", "option no-deref",
                        f"update {ref} {tip} {parent}", "prepare"]
            with self.prepared_refs(("\n".join(commands) + "\n").encode(), lock, handle, branch):
                # Updating the current branch also locks HEAD. Git refuses a
                # second symref-verify for HEAD in the same transaction.
                require(self.revision() == old, CHANGED)
                self.verify_worktrees(branch)
                if "delivery" in request:
                    require(self.delivery_matches(request, state, require_same_index=True), CHANGED)
                    folder = self.g / "syncbar-backups" / request["delivery"]["id"]
                    durable(folder / "consumed", tip.encode())
                    sync_directory(folder)
        self.prune_backups(keep_ids={backup_id})
        return {"state": self.inspect(allow_disk_cache=False)}

    def transaction(self, request, state, backup, old_tree):
        old = state["git"]["revision"]
        new = request["incoming"]["git"]["revision"]
        old_ref, new_ref, previous = self.check_target(request, state)
        tip = new["commit"]
        if tip:
            require(self.text("cat-file", "-t", oid(tip)) == "commit")
        # Allow rewritten history only on the unchanged, previously agreed active
        # branch, or when the user explicitly reviewed and approved this checkout state.
        reviewed = request.get("reviewedCheckout") == state["git"]
        if not reviewed and (old_ref != new_ref or request.get("baseline") != state["git"]):
            self.git("merge-base", old["commit"], tip, failure="The checkouts no longer share history.")
            if previous:
                self.git("merge-base", "--is-ancestor", oid(previous), tip,
                         failure=f"Branch “{new['branch']}” has different history on this device. Review both branches in Git.")
        # Git automatically locks HEAD when updating the current branch. A symbolic
        # change instead verifies HEAD's old target and locks the new ref in one transaction.
        commands = ["start", f"create {backup}/index {old_tree}"]
        if old["commit"]:
            commands.append(f"create {backup}/head {old['commit']}")
        if old_ref != new_ref:
            commands += ["option no-deref", f"symref-update HEAD {new_ref} ref {old_ref}"]
        if previous and previous != old["commit"]:
            commands.append(f"create {backup}/branch {previous}")
        commands.append("option no-deref")
        if not tip:
            # Reserve the absent branch through prepare/commit without creating a ref.
            commands.append(f"verify {new_ref}")
        elif previous == tip:
            commands.append(f"verify {new_ref} {tip}")
        elif previous:
            commands.append(f"update {new_ref} {tip} {previous}")
        else:
            commands.append(f"create {new_ref} {tip}")
        commands.append("prepare")
        return ("\n".join(commands) + "\n").encode(), previous

    @contextmanager
    def prepared_refs(self, commands, lock, handle, target):
        # Prepare and commit on the SAME Git process. Git holds its reference locks
        # after prepare. EOF before commit aborts, so a rejected prepare needs no
        # journal and no manual repair.
        failure = f"Git couldn’t prepare branch “{target}”. Check for conflicting branch names or locked Git references and try again."
        args = self.git_cmd + ["update-ref", "-m", "SyncBar Git handoff", "--stdin"]
        prepared = False
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              cwd=self.repo, env=ENV) as proc:
            try:
                proc.stdin.write(commands)
                proc.stdin.flush()
                reply = b""
                expected = b"start: ok\nprepare: ok\n"
                while len(reply) < len(expected):
                    require(select.select([proc.stdout], [], [], 55)[0], failure)
                    part = os.read(proc.stdout.fileno(), len(expected) - len(reply))
                    require(part, failure)
                    reply += part
                require(reply == expected, failure)
                self.check_lock(lock, handle)
                prepared = True
                yield
                self.check_lock(lock, handle)
                result, _ = proc.communicate(b"commit\n", timeout=55)
                require(proc.returncode == 0 and result == b"commit: ok\n", INTERRUPTED)
            except BrokenPipeError:
                raise Stop(INTERRUPTED if prepared else failure)
            finally:
                # If cancelled, closing stdin promptly releases the prepared locks.
                if proc.poll() is None:
                    proc.stdin.close()
                    try:
                        proc.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        proc.terminate()

    def matches_index(self, index, incoming, allow_disk_cache=True, *, listing_only=False):
        fingerprint, tracked, _, blobs, links = self.stage(index)
        require(fingerprint == incoming["git"]["index"] and links == incoming.get("submodules", {}), CHANGED)
        if links:
            self.verify_submodules(links)
            # A pre-transfer --info-only index has no blobs yet. The sender
            # and the actual candidate index both verify the manifest.
            if not listing_only:
                self.check_manifest(links, blobs)
        nested = self.verify_worktrees(incoming["git"]["revision"]["branch"])
        return self.work_digest(tracked, nested, index=index, allow_disk_cache=allow_disk_cache,
                                save_cache=False) == incoming["files"]

    def reuse_candidates(self, blobs, known_base, tree):
        # Find large regular files currently in the index whose on-disk working file matches size.
        # On existing checkouts, narrow to blobs that changed relative to known_base via diff-tree.
        changed_oids = None
        if known_base:
            raw = self.git("diff-tree", "-r", "--no-commit-id", "--raw", "-z", known_base, tree)
            changed_oids = set()
            parts = raw.split(b"\0")
            i = 0
            while i + 1 < len(parts):
                meta = parts[i]
                i += 2
                if not meta.startswith(b":"):
                    continue
                fields = meta[1:].split()
                if len(fields) >= 4:
                    dst_mode = fields[1]
                    dst_oid = fields[3].decode("ascii")
                    if dst_mode in (b"100644", b"100755") and not set(dst_oid) <= {"0"}:
                        changed_oids.add(dst_oid)
            if not changed_oids:
                return []

        prelim = []
        total_prelim = 0
        for name_b, (mode, blob_oid) in blobs.items():
            if mode not in (b"100644", b"100755"):
                continue
            if changed_oids is not None and blob_oid not in changed_oids:
                continue
            try:
                name_str = name_b.decode("utf-8")
            except UnicodeDecodeError:
                continue
            full = os.path.join(self.repo_b, name_b)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode) or st.st_size < REUSE_MIN_BLOB:
                continue
            prelim.append((st.st_size, name_str, blob_oid))
            total_prelim += st.st_size

        if total_prelim < REUSE_MIN_TOTAL:
            return []

        prelim.sort(key=lambda item: -item[0])
        # Deduplicate by oid while keeping at most REUSE_MAX_BLOBS entries.
        unique = []
        seen = set()
        for sz, name_str, blob_oid in prelim:
            if blob_oid in seen:
                continue
            seen.add(blob_oid)
            unique.append((sz, name_str, blob_oid))
            if len(unique) >= REUSE_MAX_BLOBS:
                break

        query = "".join(item[2] + "\n" for item in unique).encode("ascii")
        checked = self.git("cat-file", "--batch-check=%(objecttype) %(objectsize)", data=query).splitlines()
        if len(checked) != len(unique):
            return []
        candidates = []
        total = 0
        for (sz, name_str, blob_oid), line in zip(unique, checked):
            parts = line.split()
            if len(parts) == 2 and parts[0] == b"blob" and int(parts[1]) == sz:
                candidates.append({"path": name_str, "oid": blob_oid, "size": sz})
                total += sz
        return candidates if total >= REUSE_MIN_TOTAL else []

    def import_working_blobs(self, candidates, out, check_existing=False):
        if not candidates:
            return []
        have = []
        remaining = []
        if check_existing:
            valid = []
            for item in candidates:
                b_oid = oid(item["oid"])
                valid.append((item, b_oid))
            query = "".join(b_oid + "\n" for _, b_oid in valid).encode("ascii")
            checked = self.git("cat-file", "--batch-check=%(objecttype)", data=query).splitlines()
            if len(checked) == len(valid):
                for (item, b_oid), line in zip(valid, checked):
                    if line == b"blob":
                        have.append(b_oid)
                    else:
                        remaining.append(item)
            else:
                remaining = candidates
        else:
            remaining = candidates

        verified_parents = set()
        last_beat = time.monotonic()
        for item in remaining:
            if time.monotonic() - last_beat >= HEARTBEAT_SECONDS:
                write_frame(out, b"H")
                last_beat = time.monotonic()
            name = item.get("path")
            b_oid = oid(item.get("oid"))
            expected_size = item.get("size")
            if not isinstance(name, str) or not isinstance(expected_size, int) or expected_size < REUSE_MIN_BLOB:
                continue
            parts = name.split("/")
            if any(p.lower() in ("", ".", "..", ".git") for p in parts):
                continue
            rel_b = os.fsencode(name)
            try:
                verify_relative_parents(self.repo_b, rel_b, verified_parents)
            except (Stop, OSError):
                continue
            full = os.path.join(self.repo_b, rel_b)
            try:
                fd = os.open(full, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            except OSError:
                continue
            try:
                with os.fdopen(fd, "rb") as handle:
                    st = os.fstat(handle.fileno())
                    if not stat.S_ISREG(st.st_mode) or st.st_size != expected_size:
                        continue
                    hasher = blob_hasher(b_oid, st.st_size)
                    read_total = 0
                    while True:
                        if time.monotonic() - last_beat >= HEARTBEAT_SECONDS:
                            write_frame(out, b"H")
                            last_beat = time.monotonic()
                        chunk = handle.read(CHUNK_SIZE)
                        if not chunk:
                            break
                        read_total += len(chunk)
                        hasher.update(chunk)
                    if read_total != expected_size or hasher.hexdigest() != b_oid:
                        continue
                    after = os.fstat(handle.fileno())
                    if not (os.path.samestat(st, after) and st.st_ctime_ns == after.st_ctime_ns and st.st_size == after.st_size):
                        continue
                    handle.seek(0)
                    # Import verified blob bytes directly from the verified fd without buffering in Python.
                    args = self.git_cmd + ["-c", "core.bigFileThreshold=1g", "hash-object", "-w", "--no-filters", "--stdin"]
                    with subprocess.Popen(args, stdin=handle, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                          cwd=self.repo, env=ENV) as proc:
                        rc = wait_with_heartbeats(proc, out)
                        last_beat = time.monotonic()
                        got = proc.stdout.read().decode("ascii", "replace").strip()
                    if rc == 0 and got == b_oid:
                        have.append(b_oid)
            except OSError:
                continue
        return have

    def stream_export(self, request, state, out, is_seed):
        if "branchUpdates" in request:
            updates = request["branchUpdates"]
            require(updates and all(state["branches"].get(name) == oid(tip) for name, tip in updates.items()), CHANGED)
            known = self.known_commits(request["receiverTips"])
            revs = "".join(tip + "\n" for tip in set(updates.values())) + "".join("^" + tip + "\n" for tip in known)
            write_meta(out, {"ready": True})
            self._pump_pack_objects(["pack-objects", "--stdout", "--revs", "--quiet"], revs.encode(), None, out)
            write_frame(out, b"E")
            require(self.inspect(full=True, allow_disk_cache=False) == state, CHANGED)
            write_meta(out, {"state": state})
            return
        source = state["git"]["revision"]
        tip = source["commit"]
        old = "" if is_seed else request["base"]
        baseline = request.get("baseline", {}).get("revision")
        reviewed = request.get("reviewedCheckout")
        known_tips = []
        if not old:
            require(is_seed or baseline == {"branch": source["branch"], "commit": ""}, CHANGED)
            known = False
        elif baseline == {"branch": source["branch"], "commit": oid(old)}:
            # A rewritten root needn't have a merge base. If GC removed the old
            # commit on the sender, include all objects reachable from the new tip.
            known = self.git("cat-file", "--batch-check=%(objecttype)", data=f"{old}\n".encode()) == b"commit\n"
        elif isinstance(reviewed, dict) and reviewed.get("revision", {}).get("commit") == oid(old):
            known_tips = self.known_commits(request.get("receiverTips") or [old])
            known = bool(known_tips)
        else:
            self.git("merge-base", old, tip, failure="The checkouts no longer share history. Review the branches in Git.")
            known = True

        fingerprint, tracked, intent, blobs, _ = self.stage()
        if is_seed:
            self.check_children(tracked)
        require(fingerprint == state["git"]["index"], CHANGED)
        encoded = base64.b64encode(intent_bytes(intent)).decode("ascii") if intent else None
        obj_format = self.text("rev-parse", "--show-object-format")

        with tempfile.TemporaryDirectory(dir=self.g, prefix=".syncbar-exp-") as directory:
            tree = self.tree_from_index(Path(directory))
            exclude_list = request.get("excludeBlobs")
            old_known = (old in known_tips) if known_tips else known
            if not request.get("skipReuse") and exclude_list is None:
                candidates = self.reuse_candidates(blobs, old if old_known else None, tree)
                if candidates:
                    write_meta(out, {
                        "reuse": candidates,
                        "state": state,
                        "tree": tree,
                        "intent": encoded,
                        "objectFormat": obj_format,
                    })
                    return

            exclude_set = {oid(x).encode("ascii") for x in (exclude_list or [])}
            write_meta(out, {"ready": True, "tree": tree, "intent": encoded, "objectFormat": obj_format})

            tips = set(state["branches"].values()) if is_seed else ({oid(tip)} if tip else set())
            include = "".join(f"{value}\n" for value in tips)
            exclude = "".join(f"^{value}\n" for value in known_tips) if known_tips else (f"^{old}\n" if known else "")
            revs_input = f"{include}{tree}\n{exclude}".encode("ascii")
            if not exclude_set:
                self._pump_pack_objects(["pack-objects", "--stdout", "--revs", "--quiet"], revs_input, None, out)
            else:
                # Supply all tips on stdin, even with thousands of branches.
                with tempfile.TemporaryFile(dir=directory) as revisions:
                    revisions.write(revs_input)
                    revisions.seek(0)
                    self._pump_pack_objects(["pack-objects", "--stdout", "--quiet"], None, (revisions, exclude_set), out)

        write_frame(out, b"E")
        require(self.inspect(full=True, allow_disk_cache=False) == state, CHANGED)
        write_meta(out, {"state": state, "tree": tree, "intent": encoded})

    def _pump_pack_objects(self, pack_args, direct_input, rev_filter, out):
        cmd = self.git_cmd + ["-c", "core.bigFileThreshold=1g"] + pack_args
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              cwd=self.repo, env=ENV) as pack_proc:
            feed_error = [None]
            rev_proc = None

            def feed():
                nonlocal rev_proc
                try:
                    if direct_input is not None:
                        pack_proc.stdin.write(direct_input)
                    else:
                        revisions, exclude_set = rev_filter
                        rev_cmd = self.git_cmd + ["rev-list", "--objects", "--stdin"]
                        with subprocess.Popen(rev_cmd, stdin=revisions, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                              cwd=self.repo, env=ENV) as rp:
                            rev_proc = rp
                            for line in rp.stdout:
                                obj_id = line.split(b" ", 1)[0].rstrip(b"\n")
                                if obj_id not in exclude_set:
                                    pack_proc.stdin.write(line)
                            rp.wait()
                            if rp.returncode != 0:
                                feed_error[0] = DAMAGED
                    pack_proc.stdin.flush()
                except BrokenPipeError:
                    pass
                except Exception:
                    feed_error[0] = DAMAGED
                finally:
                    try:
                        pack_proc.stdin.close()
                    except OSError:
                        pass

            feeder = threading.Thread(target=feed, daemon=True)
            feeder.start()
            try:
                fd = pack_proc.stdout.fileno()
                while True:
                    ready, _, _ = select.select([fd], [], [], HEARTBEAT_SECONDS)
                    if not ready:
                        write_frame(out, b"H")
                        continue
                    chunk = os.read(fd, CHUNK_SIZE)
                    if not chunk:
                        break
                    write_frame(out, b"D", chunk)
                rc = wait_with_heartbeats(pack_proc, out)
                feeder.join(timeout=30)
                require(feed_error[0] is None, feed_error[0] or DAMAGED)
                require(rc == 0, DAMAGED)
            finally:
                if pack_proc.poll() is None:
                    pack_proc.terminate()
                    try:
                        pack_proc.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        pack_proc.kill()
                if rev_proc is not None and rev_proc.poll() is None:
                    rev_proc.terminate()

    def install_streamed_pack(self, inp, out):
        with tempfile.TemporaryDirectory(dir=self.g, prefix=".syncbar-pack-") as tmp:
            pack_path = Path(tmp) / "incoming.pack"
            cmd = self.git_cmd + ["-c", "core.bigFileThreshold=1g", "index-pack", "--stdin", "--strict", str(pack_path)]
            with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  cwd=self.repo, env=ENV) as proc:
                try:
                    last_beat = time.monotonic()
                    saw_eof = False
                    while True:
                        kind, payload = read_frame(inp)
                        if kind is None:
                            raise Stop(INTERRUPTED)
                        if kind == b"H":
                            write_frame(out, b"H")
                            last_beat = time.monotonic()
                            continue
                        if kind == b"E":
                            saw_eof = True
                            break
                        require(kind == b"D", INTERRUPTED)
                        if payload:
                            proc.stdin.write(payload)
                        if time.monotonic() - last_beat >= HEARTBEAT_SECONDS:
                            write_frame(out, b"H")
                            last_beat = time.monotonic()
                    require(saw_eof, INTERRUPTED)
                    proc.stdin.flush()
                    proc.stdin.close()
                    rc = wait_with_heartbeats(proc, out)
                    reply = proc.stdout.read().decode("ascii", "replace").strip()
                    require(rc == 0, DAMAGED)
                except BrokenPipeError:
                    raise Stop(DAMAGED)
                finally:
                    if proc.poll() is None:
                        try:
                            proc.stdin.close()
                        except OSError:
                            pass
                        proc.terminate()
                        try:
                            proc.wait(timeout=2)
                        except subprocess.TimeoutExpired:
                            proc.kill()

            # Check pack header object count (bytes 8..12 big-endian uint32). Skip installing 0-object packs.
            with pack_path.open("rb") as pf:
                header = pf.read(12)
            require(len(header) == 12 and header[:4] == b"PACK", DAMAGED)
            obj_count = struct.unpack(">I", header[8:12])[0]
            if obj_count == 0:
                return
            parts = reply.split()
            require(len(parts) == 2 and parts[0] == "pack", DAMAGED)
            pack_hash = oid(parts[1])
            pack_dir = self.g / "objects/pack"
            pack_dir.mkdir(parents=True, exist_ok=True)
            idx_path = pack_path.with_suffix(".idx")
            rev_path = pack_path.with_suffix(".rev")
            require(idx_path.is_file(), DAMAGED)

            dst_pack = pack_dir / f"pack-{pack_hash}.pack"
            dst_idx = pack_dir / f"pack-{pack_hash}.idx"
            dst_rev = pack_dir / f"pack-{pack_hash}.rev"
            # Always place .pack before .idx so concurrent Git readers never see an .idx without its .pack.
            sync_file(pack_path)
            if not dst_pack.exists():
                os.replace(pack_path, dst_pack)
            sync_file(idx_path)
            if not dst_idx.exists():
                os.replace(idx_path, dst_idx)
            if rev_path.is_file():
                sync_file(rev_path)
                if not dst_rev.exists():
                    os.replace(rev_path, dst_rev)
            sync_directory(pack_dir)

    def apply_pack(self, request, state):
        new = request["incoming"]
        target = new["git"]["revision"]["branch"]
        self.check_target(request, state)
        tree = oid(request["tree"])
        if request.get("pack") is not None:
            pack = base64.b64decode(request["pack"], validate=True)
            require(len(pack) > 0)
            self.git("index-pack", "--stdin", "--strict", data=pack, big_file=True, timeout=600)
        require(self.text("cat-file", "-t", tree) == "tree")
        backups = self.g / "syncbar-backups"
        backups.mkdir(mode=0o700, exist_ok=True)
        require(backups.is_dir() and not backups.is_symlink())
        identifier = request.get("token", make_backup_id())
        require(re.fullmatch("[0-9a-f]{32}", identifier), CHANGED)
        if "token" in request:
            require(state["git"]["revision"] == new["git"]["revision"] and
                    state["git"]["index"] != new["git"]["index"], CHANGED)
            if "delivery" in request:
                require(request["token"] != request["delivery"]["id"], CHANGED)
        backup_ref = "refs/syncbar/backups/" + identifier
        pending, lock = backups / "pending", self.g / "index.lock"
        with tempfile.TemporaryDirectory(dir=self.g, prefix=".syncbar-app-") as scratch:
            scratch = Path(scratch)
            candidate = scratch / "candidate"
            self.git("read-tree", tree, index=candidate)
            self.restore_intent(candidate, request.get("intent"))
            require(self.matches_index(candidate, new, allow_disk_cache=False), CHANGED)
            if request.get("intent"):
                # git add -N references the empty blob, omitted by write-tree.
                self.git("hash-object", "-w", "--stdin")
            # Cooperate with all normal Git writers. Only unlink a lock we created.
            with owned_index_lock(lock) as handle:
                require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
                if "mergeStamp" in request:
                    require(self.merge_stamp(target) == request["mergeStamp"], CHANGED)
                if "delivery" in request:
                    require(self.delivery_matches(request, state), CHANGED)
                old_tree = self.tree_from_index(scratch)
                commands, previous = self.transaction(request, state, backup_ref, old_tree)
                folder = backups / identifier
                folder.mkdir()
                index_present = (self.g / "index").is_file()
                if index_present:
                    durable(folder / "index", (self.g / "index").read_bytes())
                else:
                    require(not state["git"]["revision"]["commit"], CHANGED)
                record = {"before": state, "incoming": new, "previousBranchTip": previous,
                          "indexPresent": index_present, "backupRef": backup_ref}
                durable(folder / "state.json", json.dumps(record).encode())
                sync_directory(folder)
                with candidate.open("rb") as source:
                    shutil.copyfileobj(source, handle)
                handle.flush()
                os.fsync(handle.fileno())
                require(self.inspect(locked=True, allow_disk_cache=False) == state, CHANGED)
                self.verify_worktrees(target)
                if new["files"] != state["files"]:
                    require(self.matches_index(candidate, new, allow_disk_cache=False), CHANGED)
                # Keep pending on any uncertain result, including a killed SSH session.
                # No retry is allowed to overwrite a partially completed transaction.
                with self.prepared_refs(commands, lock, handle, target):
                    self.verify_submodules(new.get("submodules", {}))
                    if "delivery" in request:
                        require(self.delivery_matches(request, state), CHANGED)
                        delivery_folder = backups / request["delivery"]["id"]
                        durable(delivery_folder / "consumed", (new["git"]["revision"]["commit"] or "staged").encode())
                        sync_directory(delivery_folder)
                    durable(pending, identifier.encode())
                    sync_directory(backups)
                    sync_directory(self.g)
                require(self.revision() == new["git"]["revision"], INTERRUPTED)
                self.verify_worktrees(target)
                self.check_lock(lock, handle)
                os.replace(lock, self.g / "index")
                sync_directory(self.g)
                # Only the parent's installed index decides whether its write
                # completed. A child becoming busy belongs to the next inspect.
                require(self.stage()[0] == new["git"]["index"], INTERRUPTED)
                pending.unlink()
                sync_directory(backups)
                if "token" in request:
                    stamp = self.delivery_stamp(target)
                    if stamp is not None:
                        durable(folder / "delivered", stamp)
                        sync_directory(folder)
        self.prune_backups(keep_ids={identifier})
        return {"state": self.inspect(allow_disk_cache=False)}

    def check_parents(self):
        # An independent checkout inside another project is fine. Never turn part
        # of a parent's tracked tree (including a submodule) into a new checkout.
        for parent in self.repo.parents:
            marker = parent / ".git"
            if not os.path.lexists(marker):
                continue
            require(self.root == parent or self.root in parent.parents,
                    "The sync folder is inside another repository. Set up this checkout manually.")
            require(marker.is_dir() and not marker.is_symlink(), OCCUPIED_DIRECTORY)
            prefix = ("-C", str(parent), "--git-dir=" + str(marker), "--work-tree=" + str(parent), "--literal-pathspecs")
            name = str(self.repo.relative_to(parent))
            message = "A parent repository tracks this path. Check its files and submodules before setting up a nested checkout."
            require(not self.git(*prefix, "ls-files", "--cached", "-z", "--", name), message)
            if self.git(*prefix, "rev-parse", "--verify", "--quiet", "HEAD", absent=1):
                require(not self.git(*prefix, "ls-tree", "-z", "HEAD", "--", name), message)

    def seed_target(self):
        require(self.repo.resolve(strict=True) == self.repo and self.repo.is_dir(), CHANGED)
        self.check_parents()
        names = {name.casefold() for name in os.listdir(self.repo)}
        require(".git" not in names and not {"head", "objects", "refs"} <= names, OCCUPIED_DIRECTORY)
        require(not any(".sync-conflict-" in name for name in names), "Review the file conflicts in Activity before setup.")
        info = os.stat(self.repo)
        return f"{info.st_dev}:{info.st_ino}:{info.st_ctime_ns}"

    def check_children(self, tracked):
        # The sender's index must never claim files managed by a child checkout,
        # including a submodule or linked worktree with a .git pointer.
        visited = {b""}
        for name in tracked:
            parent = os.path.dirname(name)
            while parent not in visited:
                full = os.path.join(self.repo_b, parent)
                require(not os.path.islink(full) and not os.path.lexists(os.path.join(full, b".git")),
                        "The new repository would track files inside another checkout. Review both projects.")
                visited.add(parent)
                parent = os.path.dirname(parent)

    def seed_repository(self, request, inp=None, out=None):
        action = request["action"]
        if action == "seedProbe":
            return {"directory": self.seed_target()}
        token = request["token"]
        scratch = seed_location(self.root, token, request.get("avoidRoots", []))
        existing_scratch = action in ("seedPublish", "seedDiscard") or (
            action == "seedPrepareStream" and request.get("reuseInitialized")
        )
        if not existing_scratch:
            scratch.mkdir(mode=0o700)
        else:
            require(scratch.resolve(strict=True) == scratch and scratch.is_dir()
                    and scratch.stat().st_uid == os.getuid() and scratch.stat().st_mode & 0o077 == 0, CHANGED)
            require((scratch / "owner").read_bytes() == self.repo_b + b"\0" + token.encode(), CHANGED)
        keep = False
        try:
            if action == "seedDiscard":
                return {}
            require(self.seed_target() == request["directory"], CHANGED)
            incoming = request["incoming"]
            revision_in = incoming["git"]["revision"]
            branch = revision_in["branch"]
            staged_git = scratch / ".git"

            if action == "seedReuse":
                durable(scratch / "owner", self.repo_b + b"\0" + token.encode())
                obj_format = request.get("objectFormat", "sha1")
                require(obj_format in ("sha1", "sha256"), UNSAFE)
                self.git("-C", str(scratch), "init", "--quiet", "--template=",
                         "--initial-branch=" + branch, "--object-format=" + obj_format)
                self.bind_git_dir(staged_git)
                have = self.import_working_blobs(request.get("candidates", []), out, check_existing=False)
                keep = True
                write_meta(out, {"have": have})
                return None

            if action == "seedPrepareStream":
                tree = oid(request["tree"])
                if not existing_scratch:
                    durable(scratch / "owner", self.repo_b + b"\0" + token.encode())
                    self.git("-C", str(scratch), "init", "--quiet", "--template=",
                             "--initial-branch=" + branch,
                             "--object-format=" + ("sha1" if len(tree) == 40 else "sha256"))
                self.bind_git_dir(staged_git)
                self.branch_ref(branch)
                self.install_streamed_pack(inp, out)
                require(self.text("cat-file", "-t", tree) == "tree")
                self.git("read-tree", tree)
                self.restore_intent(self.g / "index", request.get("intent"))
                if request.get("intent"):
                    self.git("hash-object", "-w", "--stdin")
                heads = incoming["branches"]
                self.check_names(heads)
                if heads:
                    require(self.known_commits(heads.values()) == set(heads.values()))
                    commands = "".join(f"create {self.branch_ref(name)} {oid(value)}\n" for name, value in heads.items())
                    self.git("update-ref", "--stdin", data=commands.encode())
                # index-pack --strict already verified every pack object and seedReuse verified every reused blob.
                # Verify complete graph connectivity from HEAD and index without re-decompressing huge media blobs.
                fsck_cmd = self.git_cmd + ["-c", "core.bigFileThreshold=1g", "fsck", "--connectivity-only", "--no-dangling"]
                with subprocess.Popen(fsck_cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                      cwd=self.repo, env=ENV) as proc:
                    rc = wait_with_heartbeats(proc, out)
                    require(rc == 0, DAMAGED)
                require(self.revision() == revision_in and self.branches(revision_in) == incoming["branches"], CHANGED)
                self.check_children(self.stage()[1])
                require(self.matches_index(self.g / "index", incoming, allow_disk_cache=False), SEED_MISMATCH)
                fingerprint = seed_fingerprint(self.g)
                keep = True
                write_meta(out, {"fingerprint": fingerprint})
                return None

            # seedPublish
            require(seed_fingerprint(staged_git) == request["fingerprint"], CHANGED)
            self.bind_git_dir(staged_git)
            require(self.revision() == revision_in and self.branches(revision_in) == incoming["branches"], CHANGED)
            self.check_children(self.stage()[1])
            require(self.matches_index(self.g / "index", incoming, allow_disk_cache=False), SEED_MISMATCH)
            # Anchor both names to directory handles. A symlink substitution
            # must never redirect the rename or overwrite another .git.
            flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
            here = os.open(self.repo, flags)
            try:
                there = os.open(scratch, flags)
                try:
                    require(seed_fingerprint(self.g) == request["fingerprint"], CHANGED)
                    require(self.seed_target() == request["directory"], CHANGED)
                    publish_directory(there, here)
                finally:
                    os.close(there)
            finally:
                os.close(here)
            return {}
        finally:
            if not keep:
                shutil.rmtree(scratch, ignore_errors=True)


def open_context(request):
    root = Path(request["root"])
    relative = request["path"]
    # Foundation reports these system paths without their /private prefix.
    if sys.platform == "darwin" and root.parts[:2] in (("/", "var"), ("/", "tmp")):
        canonical = Path("/private") / root.relative_to("/")
        require(root.resolve(strict=True) == canonical, UNSAFE)
        root = canonical
    require(root.is_absolute() and root.resolve(strict=True) == root, "Use an absolute folder path without symbolic links.")
    if relative:
        require(all(p and p.lower() not in (".", "..", ".git") for p in relative.split("/")), UNSAFE)
    repo = root / relative
    ctx = RepoContext(root, relative, repo, request.get("exclusions", []))
    ctx.managed_children = request.get("managedChildren", {})
    return ctx


def handle(request, inp=None, out=None):
    os.umask(0o077)
    action = request["action"]
    ctx = open_context(request)
    if action == "seedDiscard":
        # The target may have vanished or become a symlink during setup.
        # Only the private staging directory and its ownership marker matter.
        return ctx.seed_repository(request, inp=inp, out=out)
    require(ctx.repo.resolve(strict=True) == ctx.repo and ctx.repo.is_dir(),
            "Check that the same folder exists without symlinks on both devices.")
    ctx.repo_info = ctx.repo.lstat()
    base_git()
    if action in ("seedProbe", "seedReuse", "seedPrepareStream", "seedPublish"):
        return ctx.seed_repository(request, inp=inp, out=out)
    require(ctx.g.is_dir() and not ctx.g.is_symlink(),
            "Select an existing checkout with its own .git directory on each device.")
    if action == "seedExportStream":
        ctx.check_parents()
    ctx.bind_checkout()

    require(action in ("preflight", "inspect", "fileDigests", "ahead", "committedIndex", "deliveryMatches", "mergeCheck", "prepareMerge",
                       "listing", "checkTarget", "apply",
                       "deleteBranch", "deleteMergedBranches", "exportStream", "seedExportStream", "receivePack", "reuseBlobs"))
    if action == "fileDigests":
        if request.get("listing") is not None:
            state = ctx.inspect(full=False, allow_disk_cache=True)
            listing = base64.b64decode(request["listing"], validate=True)
            with tempfile.TemporaryDirectory(dir=ctx.g, prefix=".syncbar-chk-") as directory:
                scratch = Path(directory) / "candidate"
                ctx.git("read-tree", "--empty", index=scratch)
                ctx.git("update-index", "--info-only", "-z", "--index-info", data=listing, index=scratch)
                ctx.restore_intent(scratch, request.get("intent"))
                _, tracked, _, _, _ = ctx.stage(scratch)
                nested = ctx.verify_worktrees(state["git"]["revision"]["branch"])
                files, digests, truncated, last_path = ctx.work_digest(
                    tracked, nested, index=scratch, allow_disk_cache=True, save_cache=False, collect_map=True
                )
            return {"state": state, "fingerprint": files, "fileDigests": digests,
                    "truncated": truncated, "lastPath": last_path}
        state, digests, truncated, last_path = ctx.inspect(full=False, allow_disk_cache=True, collect_map=True)
        return {"state": state, "fingerprint": state["files"], "fileDigests": digests,
                "truncated": truncated, "lastPath": last_path}
    is_preflight = action == "preflight"
    is_full = action in ("preflight", "exportStream", "seedExportStream", "receivePack", "reuseBlobs", "apply", "deleteBranch", "deleteMergedBranches", "prepareMerge")
    state = ctx.inspect(
        full=is_full,
        cache=request.get("cache") if action == "inspect" else None,
        force_hash=is_preflight,
        allow_disk_cache=not is_preflight,
    )
    if is_preflight:
        ctx.git("fsck", "--full", "--no-dangling", output=subprocess.DEVNULL)
    if action in ("preflight", "inspect"):
        return {"state": state, "stamp": ctx.stamp}
    require(state == {"legacyIdentity": ctx.legacy_identity, **request["expected"]}, CHANGED)

    if action == "ahead":
        other = request["incoming"]["branches"]
        occupied = {}
        details = {}
        active = state["git"]["revision"]["branch"]
        ctx.verify_worktrees(active, occupied=occupied, details=details)
        collisions = ctx.name_conflicts(set(state["branches"]) | set(other))
        all_names = set(state["branches"]) | set(other)
        entries = {p.resolve(strict=True) for p in ctx.g.glob("worktrees/*") if not p.is_symlink()}
        occupied_locations = {}
        occupied_worktrees = {}
        for name in sorted(all_names):
            ref = ctx.branch_ref(name)
            norm = normalize_ref(ref)
            if norm not in occupied:
                continue
            occupied_locations[name] = occupied[norm]
            # Only probe worktree cleanliness for branches that differ across devices.
            if state["branches"].get(name) == other.get(name):
                continue
            recs = details.get(norm, [])
            if len(recs) == 1:
                wt_state, _ = ctx.inspect_linked_worktree(recs[0], ref, state["branches"].get(name), entries)
                occupied_worktrees[name] = {"path": recs[0]["path"], "state": wt_state}
            else:
                occupied_worktrees[name] = {"path": occupied[norm], "state": "invalid"}
        merged = ctx.merged_absent(state["branches"], other, active)
        patch_merged = ctx.patch_merged_absent(state["branches"], other, active, merged)
        return {"ahead": ctx.ahead(state["branches"], other),
                "merged": sorted(merged),
                "patchMerged": sorted(patch_merged),
                "occupied": sorted(occupied_locations),
                "occupiedLocations": occupied_locations,
                "occupiedWorktrees": occupied_worktrees,
                "collisions": sorted({name for pair in collisions for name in pair})}

    if action == "committedIndex":
        return {"ok": ctx.committed_index(state["git"]["revision"]["commit"], request["base"], state["git"]["index"])}

    if action == "mergeCheck":
        return ctx.merge_check(request, state)

    if action == "prepareMerge":
        return ctx.prepare_merge(request, state)

    if action == "deliveryMatches":
        return {"ok": ctx.delivery_matches(request, state, require_same_index=bool(request.get("advanceOnly")))}

    if action == "listing":
        fingerprint, _, intent, _, _ = ctx.stage()
        require(fingerprint == state["git"]["index"], CHANGED)
        encoded = base64.b64encode(intent_bytes(intent)).decode("ascii") if intent else None
        listing = ctx.git("ls-files", "--stage", "-z")
        if intent:
            listing = b"".join(row + b"\0" for row in listing.split(b"\0")[:-1] if row.split(b"\t", 1)[1] not in intent)
        return {"state": state, "listing": base64.b64encode(listing).decode("ascii"), "intent": encoded}

    if action == "checkTarget":
        ctx.check_target(request, state)
        if state["files"] != request["incoming"]["files"]:
            # Ask Git which paths would be visible with the sender's index.
            # This temporary index needs no staged blobs and never replaces ours.
            listing = base64.b64decode(request["listing"], validate=True)
            with tempfile.TemporaryDirectory(dir=ctx.g, prefix=".syncbar-chk-") as directory:
                scratch = Path(directory) / "candidate"
                ctx.git("read-tree", "--empty", index=scratch)
                ctx.git("update-index", "--info-only", "-z", "--index-info", data=listing, index=scratch)
                ctx.restore_intent(scratch, request.get("intent"))
                if not ctx.matches_index(scratch, request["incoming"], listing_only=True):
                    return {"differentFiles": True}
        return {"state": state}

    if action == "reuseBlobs":
        ctx.check_target(request, state)
        have = ctx.import_working_blobs(request.get("candidates", []), out, check_existing=True)
        write_meta(out, {"have": have})
        return None

    if action == "receivePack":
        ctx.check_target(request, state)
        ctx.install_streamed_pack(inp, out)
        write_meta(out, {"ok": True})
        return None

    if action in ("exportStream", "seedExportStream"):
        ctx.stream_export(request, state, out, is_seed=(action == "seedExportStream"))
        return None

    if action == "deleteBranch":
        return ctx.delete_branch(request, state)
    if action == "deleteMergedBranches":
        return ctx.delete_merged_branches(request, state)
    if "branchUpdates" in request:
        return ctx.apply_branches(request, state)
    if request.get("advanceOnly"):
        return ctx.advance_commit(request, state)
    return ctx.apply_pack(request, state)


def error_response(exc):
    if isinstance(exc, Stop):
        return {"error": str(exc), "retryable": isinstance(exc, WaitingForChild) or str(exc) in (BUSY, CHANGED)}
    if isinstance(exc, FileExistsError):
        return {"error": BUSY, "retryable": True}
    if isinstance(exc, (FileNotFoundError, NotADirectoryError)):
        return {"error": "Check that this repository and Git are available on both devices."}
    return {"error": "Git couldn’t finish the check. Verify disk space, repository permissions and Git status on both devices."}


def respond(request):
    try:
        return handle(request)
    except (Stop, FileExistsError, FileNotFoundError, NotADirectoryError,
            OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        return error_response(exc)


def main():
    global _IN_BATCH
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGHUP, terminate)
    inp = sys.stdin.buffer
    out = sys.stdout.buffer
    first = inp.read(1)
    if not first:
        sys.exit(1)
    if first == b"M":
        # Framed streaming protocol: initial M frame carries JSON request.
        header_rest = read_exact(inp, 4)
        if header_rest is None:
            sys.exit(1)
        (length,) = struct.unpack(">I", header_rest)
        if length > MAX_META_FRAME:
            write_meta(out, {"error": INTERRUPTED})
            return
        raw = read_exact(inp, length)
        if raw is None:
            sys.exit(1)
        try:
            request = json.loads(raw.decode("utf-8"))
            handle(request, inp=inp, out=out)
        except (Stop, FileExistsError, FileNotFoundError, NotADirectoryError,
                OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
            write_meta(out, error_response(exc))
        return

    # Plain JSON RPC mode (single request or read-only batch list).
    payload = first + inp.read()
    request = json.loads(payload.decode("utf-8"))
    if isinstance(request, list):
        def run_item(item):
            return respond(item) if item.get("action") in ("inspect", "preflight") else {"error": UNSAFE}
        if len(request) > 1:
            # Resolve git binary and verify version once before spawning workers.
            try:
                base_git()
            except Stop as exc:
                out.write(json.dumps([{"error": str(exc)}] * len(request), ensure_ascii=True).encode("ascii") + b"\n")
                out.flush()
                return
            _IN_BATCH = True
            workers = min(8, os.cpu_count() or 4, len(request))
            with ThreadPoolExecutor(max_workers=workers) as pool:
                response = list(pool.map(run_item, request))
        else:
            response = [run_item(item) for item in request]
    else:
        response = respond(request)
    out.write(json.dumps(response, ensure_ascii=True).encode("ascii") + b"\n")
    out.flush()


main()
