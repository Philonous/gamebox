#!/usr/bin/env python3
"""Turn an strace file-activity log into a candidate mount/roMount list.

Reads a log produced by `strace -f -qq -y -s 4096 -e trace=%file` and reports
which paths the traced program actually used, rolled up to directories, with
each one classified read-write or read-only. See gamebox-trace.sh.
"""

import argparse
import os
import re

# Prefixes that are never interesting: the store is always bound into the
# sandbox, the kernel filesystems are synthesised by bwrap itself, and the
# profile directories are symlink farms into the store -- an app walking its own
# profile for fonts and icons contributes a hundred lines and no information.
# (/etc/fonts and friends resolve into the store too but are NOT listed here:
# they are real mount candidates, which is why the engine binds them.)
DENY = (
    "/nix",
    "/proc",
    "/sys",
    "/dev",
    "/run/current-system",
    "/run/booted-system",
    "/etc/profiles/per-user",
    # The sandbox gives every run a private tmpfs /tmp, so the per-run scratch
    # files an app leaves there are never something to bind.
    "/tmp",
    "/var/tmp",
)
HOME_DENY = (".nix-profile", ".local/state/nix/profile")

# Paths the base sandbox already binds (see lib/sandbox-engine.sh). Reporting
# them is useful -- they confirm the app needs them -- but putting them in the
# generated snippet would just be noise to paste and delete.
BASE = (
    "/etc/fonts",
    "/etc/machine-id",
    "/etc/resolv.conf",
    "/etc/ssl",
    "/etc/static/fonts",
    "/etc/static/ssl",
    "/run/current-system/sw",
)

# Directories that must never be emitted as a mount: their subtree trivially
# clears any threshold, so collapsing into one would propose binding the whole
# home directory. The walk always descends past these.
STOP = {
    "/",
    "/etc",
    "/home",
    "/run",
    "/run/user",
    "/usr",
    "/var",
}

# Syscalls whose very presence means the path was modified.
WRITE_CALLS = {
    "chmod", "chown", "creat", "fchmodat", "fchmodat2", "fchownat", "lchown",
    "link", "linkat", "mkdir", "mkdirat", "mknod", "mknodat", "removexattr",
    "rename", "renameat", "renameat2", "rmdir", "setxattr", "symlink",
    "symlinkat", "truncate", "unlink", "unlinkat", "utime", "utimensat",
    "utimes",
}

# Shared libraries are the dynamic linker walking its search path. There are
# thousands of these misses and none of them is ever a mount.
SOLIB = re.compile(r"\.so(\.\d+)*$|/glibc-hwcaps/")

# open(2) flags that mean the same thing.
WRITE_FLAGS = ("O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC", "O_APPEND")

# Both arguments are real paths. (symlink/symlinkat are deliberately absent:
# their first argument is the link text, which need not be a path at all.)
TWO_PATH_CALLS = {"link", "linkat", "rename", "renameat", "renameat2"}

LINE = re.compile(
    r"""^
    (?:(?P<pid>\d+)\s+)?            # -f prefixes every line with a pid
    (?:
      <\.\.\.\s(?P<resumed>\w+)\sresumed>(?P<rest>.*)
      |
      (?P<call>\w+)\((?P<args>.*)
    )$""",
    re.VERBOSE,
)
QUOTED = re.compile(r'"((?:[^"\\]|\\.)*)"')
# strace -y annotates a descriptor argument as `3</abs/path>`.
DIRFD = re.compile(r"^\s*(?:AT_FDCWD|(?:-?\d+)<(?P<path>[^>]*)>)\s*,")
RESULT = re.compile(r"=\s+(?P<ret>-?\d+|\?)(?:\s+(?P<errno>E[A-Z0-9]+))?")


def unescape(s):
    """Decode strace's C-style string escapes."""
    try:
        return s.encode("latin-1", "backslashreplace").decode("unicode_escape")
    except (UnicodeDecodeError, UnicodeEncodeError):
        return s


def paths_of(call, args):
    """The filesystem paths named by one syscall's argument list."""
    quoted = [unescape(m.group(1)) for m in QUOTED.finditer(args)]
    if not quoted:
        return []
    if call.startswith("exec"):
        # The second argument is argv, not a list of paths.
        quoted = quoted[:1]
    elif call in TWO_PATH_CALLS:
        quoted = quoted[:2]
    else:
        quoted = quoted[:1]

    dirfd = DIRFD.match(args)
    base = dirfd.group("path") if dirfd else None

    out = []
    for p in quoted:
        if p.startswith("/"):
            out.append(os.path.normpath(p))
        elif base and base.startswith("/"):
            # An *at() call relative to a descriptor -y resolved for us.
            out.append(os.path.normpath(os.path.join(base, p)))
        # Anything else is relative to a cwd the log does not record; skipping
        # it is better than guessing the analysis machine's cwd.
    return out


class Node:
    __slots__ = ("children", "hits", "written")

    def __init__(self):
        self.children = {}
        self.hits = 0
        self.written = False


class Tree:
    def __init__(self):
        self.root = Node()

    def add(self, path, written):
        node = self.root
        for part in path.strip("/").split("/"):
            node = node.children.setdefault(part, Node())
        node.hits += 1
        node.written = node.written or written

    def totals(self, node):
        """(subtree hits, distinct touched paths, anything written)."""
        hits = node.hits
        files = 1 if node.hits else 0
        written = node.written
        for child in node.children.values():
            c_hits, c_files, c_written = self.totals(child)
            hits += c_hits
            files += c_files
            written = written or c_written
        return hits, files, written


def sole_path(tree, node, path):
    """The one touched path in a subtree known to contain exactly one."""
    if node.hits:
        return path
    for name, child in node.children.items():
        found = sole_path(tree, child, path + "/" + name)
        if found:
            return found
    return None


def walk(tree, node, path, threshold, stop, out):
    """Emit the shallowest directories worth binding, depth-first.

    A subtree is rolled up into one entry once it is busy enough (the
    threshold), which is what turns a thousand
    ~/.mozilla/firefox/x.default/storage/default/https+++.../ leaves into a
    single $HOME/.mozilla. A quiet subtree is descended into instead, so a
    handful of scattered accesses do not propose binding a whole tree; raising
    the threshold therefore yields deeper, narrower paths and lowering it
    yields shallower, broader ones.
    """
    hits, files, written = tree.totals(node)
    if not files:
        return
    if path in stop or not path:
        for name, child in sorted(node.children.items()):
            walk(tree, child, path + "/" + name, threshold, stop, out)
        return
    if files == 1:
        # One lone path under here: name it, not the directory holding it.
        out.append((sole_path(tree, node, path), hits, files, written))
        return
    if hits >= threshold:
        out.append((path, hits, files, written))
        return
    # Quiet, but the files sit right here -- a directory is still the right
    # grain to bind, since apps write lock and temp files beside them.
    if any(c.hits and not c.children for c in node.children.values()):
        out.append((path, hits, files, written))
        return
    for name, child in sorted(node.children.items()):
        walk(tree, child, path + "/" + name, threshold, stop, out)


def parse(log, deny):
    """-> (used, probed, skipped) where used is {path: written}."""
    used, probed = {}, {}
    pending, skipped = {}, 0

    with open(log, "r", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line or line.startswith(("---", "+++")):
                continue
            m = LINE.match(line)
            if not m:
                continue
            pid = m.group("pid") or "-"

            if m.group("resumed"):
                held = pending.pop(pid, None)
                if not held:
                    continue
                call, paths, written = held
                tail = m.group("rest")
            else:
                call, args = m.group("call"), m.group("args")
                paths = paths_of(call, args)
                written = call in WRITE_CALLS or any(f in args for f in WRITE_FLAGS)
                if line.endswith("<unfinished ...>"):
                    pending[pid] = (call, paths, written)
                    continue
                tail = args

            if not paths:
                skipped += 1
                continue

            res = RESULT.search(tail)
            failed = bool(res) and res.group("ret") == "-1"
            for path in paths:
                if path == "/" or path.startswith(deny):
                    continue
                if failed:
                    probed[path] = probed.get(path, 0) + 1
                else:
                    used[path] = used.get(path, False) or written
    return used, probed, skipped


def pretty(path, home):
    if path == home:
        return "$HOME"
    if home and path.startswith(home + "/"):
        return "$HOME/" + path[len(home) + 1:]
    return path


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--log", required=True)
    ap.add_argument("--threshold", type=int, default=10)
    ap.add_argument("--home", default=os.path.expanduser("~"))
    args = ap.parse_args()

    home = args.home.rstrip("/")
    deny = DENY + tuple(os.path.join(home, d) for d in HOME_DENY if home)
    used, probed, skipped = parse(args.log, deny)

    stop = set(STOP)
    # Never collapse the home directory or the shared config/data containers:
    # a single entry for any of them would mean binding everything.
    if home:
        parent = home
        while parent and parent != "/":
            stop.add(parent)
            parent = os.path.dirname(parent)
        for sub in (".config", ".local", ".local/share", ".local/state",
                    ".cache", ".var", ".var/app"):
            stop.add(os.path.join(home, sub))
    tree = Tree()
    for path, written in used.items():
        tree.add(path, written)

    entries = []
    walk(tree, tree.root, "", args.threshold, stop, entries)
    # Distinct files touched tracks importance far better than raw hit count:
    # a polled file racks up thousands of hits and means nothing.
    entries.sort(key=lambda e: (-e[2], -e[1], e[0]))

    if not entries:
        print("gamebox-trace: nothing outside the store was touched.")
        return

    rows = [
        (pretty(p, home), f"{h} hit{'' if h == 1 else 's'}",
         f"{f} file{'' if f == 1 else 's'}", "rw" if w else "ro")
        for p, h, f, w in entries
    ]
    wide = [max(len(r[i]) for r in rows) for i in range(3)]
    for name, hits, files, mode in rows:
        print(f"{name:<{wide[0]}}  {hits:>{wide[1]}}  {files:>{wide[2]}}  {mode}")

    # Paths it looked for and did not find. These are not mounts -- they are
    # what the app would ALSO have used, which is often what tells you which
    # of several conventional locations it actually prefers.
    gone = Tree()
    for path, count in probed.items():
        if path in used or os.path.exists(path) or SOLIB.search(path):
            continue
        for _ in range(count):
            gone.add(path, False)
    missing = []
    walk(gone, gone.root, "", args.threshold, stop, missing)
    missing.sort(key=lambda e: (-e[2], -e[1], e[0]))
    if missing:
        print("\nprobed but absent on host (it would look here too):")
        for path, _, files, _w in missing[:20]:
            extra = f"  ({files} paths)" if files > 1 else ""
            print(f"  {pretty(path, home)}{extra}")
        if len(missing) > 20:
            print(f"  ... and {len(missing) - 20} more")

    base = [p for p, _, _, _ in entries if p.startswith(BASE)]
    new = [e for e in entries if not e[0].startswith(BASE)]
    rw = [pretty(p, home) for p, _, _, w in new if w]
    ro = [pretty(p, home) for p, _, _, w in new if not w]
    print()
    for attr, paths in (("mount", rw), ("roMount", ro)):
        if not paths:
            continue
        print(f"  {attr} = [")
        for p in paths:
            print(f'    "{p}"')
        print("  ];")

    if base:
        print("\nalready bound by the base sandbox, left out of the snippet:")
        print("  " + "  ".join(base))

    if skipped:
        print(f"\n({skipped} accesses skipped: relative paths with no "
              "resolvable directory descriptor)")


if __name__ == "__main__":
    main()
