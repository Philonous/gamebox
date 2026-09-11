#!/usr/bin/env python3
"""Turn an strace file-activity log into a candidate mount/roMount list.

Reads a log produced by `strace -f -qq -y -s 4096 -e trace=%file` and reports
which paths the traced program actually used, rolled up to directories, with
each one classified read-write or read-only. See gamebox-trace.sh.
"""

import argparse
import fnmatch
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
    # The dynamic linker's own configuration. Every program reads it and no
    # sandbox is ever fixed by binding it.
    "/etc/ld.so.conf",
    "/etc/ld.so.cache",
    "/etc/ld.so.preload",
    "/etc/ld-nix.so.preload",
    # Shell startup files. These appear whenever anything in the process tree
    # spawns a shell, which says something about the launcher and nothing about
    # the app.
    "/etc/profile",
    "/etc/bashrc",
    "/etc/inputrc",
    "/etc/shells",
    "/etc/zshrc",
    "/etc/zprofile",
    "/etc/zshenv",
    "/etc/zinputrc",
)
# Symlink farms: directories of links into the store or into other apps' data.
# Matched as a pattern rather than under one home, so a trace analysed against a
# different $HOME than it was taken under still filters them.
FARM = re.compile(
    r"(^|/)(\.nix-profile"
    r"|\.local/state/nix/profiles?"
    r"|\.local/share/flatpak/exports)(/|$)")

# Paths the base sandbox already binds (see lib/sandbox-engine.sh). Reporting
# them is useful -- they confirm the app needs them -- but putting them in the
# generated snippet would just be noise to paste and delete.
BASE = (
    "/etc/fonts",
    "/etc/group",
    "/etc/hosts",
    "/etc/localtime",
    "/etc/machine-id",
    "/etc/nsswitch.conf",
    "/etc/os-release",
    "/etc/passwd",
    "/etc/resolv.conf",
    "/etc/ssl",
    "/etc/static/fonts",
    "/etc/static/ssl",
    "/etc/zoneinfo",
    "/run/current-system/sw",
    "/run/opengl-driver",
    "/run/opengl-driver-32",
)
# Bound by the engine only for a GUI sandbox, and relative to the home, so it is
# assembled at run time.
BASE_HOME = (".Xauthority",)

# Paths whose presence means the app wanted a capability the sandbox withholds,
# rather than a directory it wanted to read. Worth a sentence each: they are the
# difference between "add a mount" and "this will not work here".
NOTES = {
    "/run/udev": "device enumeration -- game controllers and hotplug",
    "/run/dbus": "the D-Bus system bus",
}
RUNTIME_NOTES = {
    "bus": "the D-Bus session bus",
    "at-spi": "the accessibility bus",
}

# Credentials and keys. Never put in the snippet, but never silently dropped
# either: an app reaching for your SSH keys is the most valuable thing a trace
# can tell you, and it should not scroll past as one row among forty.
SENSITIVE = (
    "/etc/gshadow",
    "/etc/shadow",
    "/etc/ssh",
    "/etc/sudoers",
)
SENSITIVE_HOME = (
    ".aws",
    ".config/gcloud",
    ".docker",
    ".git-credentials",
    ".gnupg",
    ".kube",
    ".local/share/keyrings",
    ".netrc",
    ".password-store",
    # NSS: cert9.db / key4.db, holding user CAs and client-certificate private
    # keys. Chromium and Electron apps use it; Firefox keeps its own copy in the
    # profile. It always looks written because NSS opens those SQLite files
    # O_RDWR and locks them even to read.
    ".pki",
    ".ssh",
)

# Touched by every dynamically linked program that starts up and resolves a
# name. Reported apart from the app's own paths so they do not read as a
# finding; whether to bind them is a property of the sandbox, not of the app.
SYSTEM = (
    "/run/dbus",
    "/run/udev",
    "/etc/gai.conf",
    "/etc/host.conf",
    "/etc/nix",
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

# Both arguments are real paths.
TWO_PATH_CALLS = {"link", "linkat", "rename", "renameat", "renameat2"}

# The path is the LAST string argument: the first is the link text, which need
# not be a path at all (Firefox writes "127.0.0.1:+3919" into its profile lock).
LAST_PATH_CALLS = {"symlink", "symlinkat"}

# Takes a quoted string that is not an accessed path: quotactl's is a filesystem
# type, and getcwd's is the buffer the kernel wrote the cwd into -- reading it as
# a path makes every trace look like it depends on the directory you launched it
# from.
NON_PATH_CALLS = {"getcwd", "quotactl", "quotactl_fd"}

# Calls that actually touch a path's contents, as opposed to asking whether it is
# there. opendir is an openat with O_DIRECTORY, so enumeration counts too.
OPEN_CALLS = {"creat", "open", "openat", "openat2"}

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
# strace -y annotates a descriptor argument with its path -- `3</abs/path>`, and
# AT_FDCWD with the process's cwd as `AT_FDCWD</abs/cwd>`. The annotation is
# optional: without -y, or for a descriptor strace cannot resolve, the bare form
# appears instead.
DIRFD = re.compile(r"^\s*(?:AT_FDCWD|-?\d+)(?:<(?P<path>[^>]*)>)?\s*,")
RESULT = re.compile(r"=\s+(?P<ret>-?\d+|\?)(?:\s+(?P<errno>E[A-Z0-9]+))?")


def unescape(s):
    """Decode strace's C-style string escapes."""
    try:
        return s.encode("latin-1", "backslashreplace").decode("unicode_escape")
    except (UnicodeDecodeError, UnicodeEncodeError):
        return s


def paths_of(call, args):
    """-> (paths named by one syscall's arguments, count that could not be resolved)."""
    if call in NON_PATH_CALLS:
        return [], 0
    quoted = [unescape(m.group(1)) for m in QUOTED.finditer(args)]
    if not quoted:
        return [], 0
    if call in LAST_PATH_CALLS:
        quoted = quoted[-1:]
    elif call in TWO_PATH_CALLS:
        quoted = quoted[:2]
    else:
        # For exec* the second argument is argv, not a list of paths; for
        # everything else there is only one path and it comes first.
        quoted = quoted[:1]

    dirfd = DIRFD.match(args)
    base = dirfd.group("path") if dirfd else None

    out, dropped = [], 0
    for p in quoted:
        if p.startswith("/"):
            out.append(os.path.normpath(p))
        elif base and base.startswith("/"):
            # Relative to a directory descriptor, or to the cwd, that -y named.
            out.append(os.path.normpath(os.path.join(base, p)))
        else:
            # Relative to a cwd the log does not record. Guessing the analysis
            # machine's cwd would invent paths, so count it and move on.
            dropped += 1
    return out, dropped


class Node:
    __slots__ = ("children", "hits", "written", "opened")

    def __init__(self):
        self.children = {}
        self.hits = 0
        self.written = False
        self.opened = False


class Tree:
    def __init__(self):
        self.root = Node()

    def add(self, path, written, opened):
        node = self.root
        for part in path.strip("/").split("/"):
            node = node.children.setdefault(part, Node())
        node.hits += 1
        node.written = node.written or written
        node.opened = node.opened or opened

    def totals(self, node):
        """(subtree hits, distinct paths, anything written, anything opened)."""
        hits = node.hits
        files = 1 if node.hits else 0
        written, opened = node.written, node.opened
        for child in node.children.values():
            c_hits, c_files, c_written, c_opened = self.totals(child)
            hits += c_hits
            files += c_files
            written = written or c_written
            opened = opened or c_opened
        return hits, files, written, opened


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
    hits, files, written, opened = tree.totals(node)
    if not files:
        return
    if path in stop or not path:
        for name, child in sorted(node.children.items()):
            walk(tree, child, path + "/" + name, threshold, stop, out)
        return
    if files == 1:
        # One lone path under here: name it, not the directory holding it.
        out.append((sole_path(tree, node, path), hits, files, written, opened))
        return
    if hits >= threshold:
        out.append((path, hits, files, written, opened))
        return
    # Quiet, but the files sit right here -- a directory is still the right
    # grain to bind, since apps write lock and temp files beside them.
    if any(c.hits and not c.children for c in node.children.values()):
        out.append((path, hits, files, written, opened))
        return
    for name, child in sorted(node.children.items()):
        walk(tree, child, path + "/" + name, threshold, stop, out)


def parse(log, deny, exclude):
    """-> (used, probed, skipped); used is {path: (written, opened)}."""
    used, probed = {}, {}
    pending, skipped = {}, 0

    with open(log, "r", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            # Signal and exit lines, with or without the -f pid prefix.
            if not line or "---" in line[:12] or "+++" in line[:12]:
                continue
            m = LINE.match(line)
            if not m:
                continue
            pid = m.group("pid") or "-"

            if m.group("resumed"):
                held = pending.pop(pid, None)
                if not held:
                    continue
                call, paths, written, opened = held
                tail = m.group("rest")
            else:
                call, args = m.group("call"), m.group("args")
                paths, dropped = paths_of(call, args)
                skipped += dropped
                written = call in WRITE_CALLS or any(f in args for f in WRITE_FLAGS)
                opened = written or call in OPEN_CALLS or call.startswith("exec")
                if line.endswith("<unfinished ...>"):
                    pending[pid] = (call, paths, written, opened)
                    continue
                tail = args

            if not paths:
                continue

            res = RESULT.search(tail)
            failed = bool(res) and res.group("ret") == "-1"
            for path in paths:
                if path == "/" or path.startswith(deny) or FARM.search(path):
                    continue
                if any(fnmatch.fnmatch(path, pat) for pat in exclude):
                    continue
                if failed:
                    probed[path] = probed.get(path, 0) + 1
                else:
                    was_w, was_o = used.get(path, (False, False))
                    used[path] = (was_w or written, was_o or opened)
    return used, probed, skipped


def pretty(path, home):
    if path == home:
        return "$HOME"
    if home and path.startswith(home + "/"):
        return "$HOME/" + path[len(home) + 1:]
    return path


def table(rows):
    """Print (name, hits, files, mode) rows in aligned columns."""
    wide = [max(len(r[i]) for r in rows) for i in range(3)]
    for name, hits, files, mode in rows:
        print(f"{name:<{wide[0]}}  {hits:>{wide[1]}}  {files:>{wide[2]}}  {mode}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--log", required=True)
    ap.add_argument("--threshold", type=int, default=10)
    ap.add_argument("--home", default=os.path.expanduser("~"))
    ap.add_argument("--exclude", action="append", default=[],
                    metavar="GLOB", help="drop paths matching this glob")
    args = ap.parse_args()

    home = args.home.rstrip("/")
    runtime = os.environ.get("XDG_RUNTIME_DIR", "/run/user/%d" % os.getuid())

    def under_home(names):
        return tuple(os.path.join(home, n) for n in names) if home else ()

    deny = DENY
    # A log analysed elsewhere (--raw) may carry the literal /run/user/<uid>
    # form while this process has XDG_RUNTIME_DIR set to something else.
    runtimes = tuple({runtime, "/run/user/%d" % os.getuid()})
    base = BASE + under_home(BASE_HOME)
    xauth = os.environ.get("XAUTHORITY")
    if xauth:
        base += (os.path.normpath(xauth),)
    sensitive = SENSITIVE + under_home(SENSITIVE_HOME)

    used, probed, skipped = parse(args.log, deny, args.exclude)

    # You cannot bind what is not there. This is also what removes the whole
    # environment a buildFHSEnv launcher (steam-run and friends) constructs for
    # itself: it really does mkdir /usr/lib and write /etc/ld.so.conf, but only
    # inside its own mount namespace, so none of it exists once it has exited.
    used = {p: v for p, v in used.items() if os.path.lexists(p)}

    stop = set(STOP)
    # The runtime directory itself is never one entry: its children are separate
    # capabilities (a Wayland socket, the bus, dconf's shm) and the group below
    # names them one by one.
    stop.update(runtimes)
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
    for path, (written, opened) in used.items():
        tree.add(path, written, opened)

    entries = []
    walk(tree, tree.root, "", args.threshold, stop, entries)

    # Nothing in here was ever opened or written -- a stat, an access(), a
    # readlink. That is a program asking whether a location exists, not using it,
    # and binding it would change nothing. This is what drops the directory the
    # trace was launched from (every process stats its cwd on the way up), a
    # linker probing /usr/lib, and a socket like /run/udev/control that libudev
    # stats to see whether the daemon is running. Credential paths are exempt:
    # that an app so much as looked at ~/.gnupg is worth saying out loud.
    entries = [e for e in entries
               if e[3] or e[4] or e[0].startswith(sensitive)]

    # Distinct files touched tracks importance far better than raw hit count:
    # a polled file racks up thousands of hits and means nothing.
    entries.sort(key=lambda e: (-e[2], -e[1], e[0]))

    if not entries:
        print("gamebox-trace: nothing outside the store was touched.")
        return

    groups = {"candidate": [], "base": [], "system": [], "sensitive": [],
              "runtime": []}
    for e in entries:
        path = e[0]
        if path.startswith(sensitive):
            groups["sensitive"].append(e)
        elif any(path == r or path.startswith(r + "/") for r in runtimes):
            groups["runtime"].append(e)
        elif path.startswith(base):
            groups["base"].append(e)
        elif path.startswith(SYSTEM):
            groups["system"].append(e)
        else:
            groups["candidate"].append(e)

    if groups["candidate"]:
        table([(pretty(p, home), f"{h} hit{'' if h == 1 else 's'}",
                f"{f} file{'' if f == 1 else 's'}", "rw" if w else "ro")
               for p, h, f, w, _o in groups["candidate"]])
    else:
        print("gamebox-trace: nothing outside the base sandbox was touched.")

    if groups["sensitive"]:
        print("\nSENSITIVE — touched, but do not bind unless you mean to:")
        for p, h, _f, w, _o in groups["sensitive"]:
            print(f"  {pretty(p, home)}  ({h} hit{'' if h == 1 else 's'},"
                  f" {'written' if w else 'read'})")

    # Paths it looked for and did not find. These are not mounts -- they are
    # what the app would ALSO have used, which is often what tells you which
    # of several conventional locations it actually prefers.
    gone = Tree()
    for path, count in probed.items():
        if path in used or os.path.lexists(path) or SOLIB.search(path):
            continue
        for _ in range(count):
            gone.add(path, False, False)
    missing = []
    walk(gone, gone.root, "", args.threshold, stop, missing)
    missing.sort(key=lambda e: (-e[2], -e[1], e[0]))
    if missing:
        print("\nprobed but absent on host (it would look here too):")
        for path, _, files, _w, _o in missing[:20]:
            extra = f"  ({files} paths)" if files > 1 else ""
            print(f"  {pretty(path, home)}{extra}")
        if len(missing) > 20:
            print(f"  ... and {len(missing) - 20} more")

    rw = [pretty(p, home) for p, _, _, w, _o in groups["candidate"] if w]
    ro = [pretty(p, home) for p, _, _, w, _o in groups["candidate"] if not w]
    if rw or ro:
        print()
        for attr, paths in (("mount", rw), ("roMount", ro)):
            if not paths:
                continue
            print(f"  {attr} = [")
            for p in paths:
                print(f'    "{p}"')
            print("  ];")

    if groups["runtime"]:
        names = []
        for e in groups["runtime"]:
            rest = e[0]
            for r in runtimes:
                if rest.startswith(r + "/"):
                    rest = rest[len(r) + 1:]
                    break
            names.append(rest.split("/")[0] or os.path.basename(rest))
        names = sorted(set(names))
        print("\nyour $XDG_RUNTIME_DIR is a fresh tmpfs in the sandbox, with only"
              " the display and\naudio sockets bound into it; these were touched:")
        print("  " + "  ".join(names))

    if groups["system"]:
        print("\nsystem basics, touched by every program, left out of the"
              " snippet:")
        print("  " + "  ".join(pretty(e[0], home) for e in groups["system"]))

    if groups["base"]:
        print("\nalready bound by the base sandbox, left out of the snippet:")
        print("  " + "  ".join(pretty(e[0], home) for e in groups["base"]))

    # Capabilities the app reached for that the sandbox has no way to grant. The
    # answer to these is never a mount, so they are said once, plainly, after
    # everything else.
    notes = dict(NOTES)
    for r in runtimes:
        for name, what in RUNTIME_NOTES.items():
            notes[f"{r}/{name}"] = what
    said = []
    for e in entries:
        for prefix, what in notes.items():
            if (e[0] == prefix or e[0].startswith(prefix + "/")) \
                    and prefix not in said:
                said.append(prefix)
                print(f"\nnote: {pretty(prefix, home)} is {what}, which this"
                      " sandbox does not provide.")

    if skipped:
        print(f"\n({skipped} accesses skipped: relative paths with no "
              "resolvable directory descriptor)")


if __name__ == "__main__":
    main()
