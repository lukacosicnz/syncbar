"""Find primary checkouts inside a share. Do not invoke Git or follow links."""
from concurrent.futures import ThreadPoolExecutor
import errno
import json
import os
from pathlib import Path
import sys

# Skip Syncthing's private directories, dependency stores and machine-local workspaces.
# Keep looking inside ordinary checkouts: a project can contain several independent repos.
SKIP = {
    ".git", ".stfolder", ".stignore", ".stversions", ".worktrees", ".build", ".swiftpm",
    ".cache", ".gradle", ".venv", ".yarn", ".pnpm-store", "__pycache__",
    "deriveddata", "node_modules", "pods", "vendor",
}
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def scan_dir(fd, relative, found):
    children = []
    with os.scandir(fd) as entries:
        for entry in entries:
            if entry.name == ".git":
                if not entry.is_dir(follow_symlinks=False):
                    # A linked worktree or submodule has a .git file. Leave its subtree alone.
                    return None
                found.append(relative)
                continue
            if not entry.is_dir(follow_symlinks=False):
                continue
            name = entry.name.casefold()
            if name in SKIP or ".sync-conflict-" in name or name.startswith(".syncthing."):
                continue
            if name == "worktrees" and relative.rpartition("/")[2].casefold() in (".claude", ".codex", ".cursor", ".t3"):
                continue
            # Invalid UTF-8 on Linux cannot round-trip through JSON on the Mac.
            # Skip that path rather than losing the rest of the scan.
            try:
                entry.name.encode("utf-8")
            except UnicodeEncodeError:
                continue
            children.append(entry.name)
    return children


def visit(fd, relative, found):
    children = scan_dir(fd, relative, found)
    if not children:
        return
    for name in children:
        try:
            # Anchor each open at the parent even if something is renamed during a scan.
            child = os.open(name, DIRECTORY, dir_fd=fd)
        except OSError as error:
            if error.errno in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP, errno.EACCES, errno.EPERM):
                continue
            raise
        try:
            visit(child, relative + "/" + name if relative else name, found)
        finally:
            os.close(child)


def discover(root):
    if not root.is_absolute() or root == Path("/"):
        raise ValueError()
    canonical = root.resolve(strict=True)
    if canonical != root:
        # Match the system aliases accepted by the handoff helper on macOS.
        if (sys.platform != "darwin" or root.parts[:2] not in (("/", "var"), ("/", "tmp"))
                or canonical != Path("/private") / root.relative_to("/")):
            raise ValueError()
    found = []
    fd = os.open(canonical, DIRECTORY)
    try:
        children = scan_dir(fd, "", found)
        if children:
            # Anchor top-level opens at the root fd before fanning out across threads.
            opened = []
            try:
                for name in children:
                    try:
                        opened.append((os.open(name, DIRECTORY, dir_fd=fd), name))
                    except OSError as error:
                        if error.errno in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP, errno.EACCES, errno.EPERM):
                            continue
                        raise
                workers = min(8, os.cpu_count() or 4, len(opened))
                if workers <= 1:
                    for child_fd, name in opened:
                        visit(child_fd, name, found)
                else:
                    def walk_one(item):
                        child_fd, name = item
                        local = []
                        visit(child_fd, name, local)
                        return local

                    with ThreadPoolExecutor(max_workers=workers) as pool:
                        for local in pool.map(walk_one, opened):
                            found.extend(local)
            finally:
                for child_fd, _ in opened:
                    os.close(child_fd)
    finally:
        os.close(fd)
    return sorted(found)


try:
    result = discover(Path(json.load(sys.stdin)["root"]))
    print(json.dumps(result))
except (OSError, ValueError, RuntimeError):
    print("null")
