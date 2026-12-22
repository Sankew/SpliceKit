"""Developer-only deployment into existing enhanced Final Cut Pro copies.

The Patcher owns installation and repairs. Imports are side-effect free so the
developer MCP and watchdog can use the same identity and publication checks.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import ctypes
import errno
import fcntl
import hashlib
import json
import mmap
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unicodedata
import uuid


BINARY = "Contents/MacOS/Final Cut Pro"
FRAMEWORK = "Contents/Frameworks/SpliceKit.framework"
DEPENDENCY = b"@rpath/SpliceKit.framework/Versions/A/SpliceKit"
EDITIONS = {"standard": "com.apple.FinalCut", "creator": "com.apple.FinalCutApp"}
MEDIA_HELPERS = ("yt-dlp", "ffmpeg", "ffprobe")
PENDING = ".SpliceKit-deploy-pending"
SUPPORT = "Library/Application Support/SpliceKit"


def installation():
    return Path.home() / "Applications/SpliceKit"


def identity(path):
    """Only ENOENT means absent. A dangling link still owns its name."""
    try:
        item = path.lstat()
    except FileNotFoundError:
        return None
    return (item.st_dev, item.st_ino)


def regular(path):
    return stat.S_ISREG(path.lstat().st_mode)


def directory(path):
    if not stat.S_ISDIR(path.lstat().st_mode):
        raise RuntimeError(f"Expected an ordinary directory at {path}")


def check_parents(parent, root):
    directory(root)
    current = root
    for component in parent.relative_to(root).parts:
        if component == "..":
            raise RuntimeError(f"Invalid destination {parent}")
        current /= component
        directory(current)


@contextmanager
def install_lock(parent):
    """Share the persistent, never-unlinked lock with the Swift Patcher."""
    directory(parent)
    path = parent / ".splicekit-install.lock"
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    fd = os.open(path, flags, 0o600)
    try:
        def verify():
            item = os.fstat(fd)
            if (not stat.S_ISREG(item.st_mode) or item.st_nlink != 1
                    or identity(path) != (item.st_dev, item.st_ino)):
                raise RuntimeError(f"Installation lock changed at {path}. Check it and retry.")
        verify()
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError("Another installation or launch is in progress. Wait for it to finish and retry.") from exc
        verify()
        yield verify
    finally:
        os.close(fd)


def recovery_path(app):
    name = unicodedata.normalize("NFC", app.name).lower().encode("utf-8")
    return app.parent / (".SpliceKit-recovery-" + hashlib.sha256(name).hexdigest())


def check_pending(parent, *, recovering=False):
    if not recovering and identity(parent / PENDING) is not None:
        raise RuntimeError(f"Developer deployment needs recovery. Keep {parent / PENDING} and see the deployment guide.")
    if identity(parent / ".SpliceKit-install-pending") is not None or any(
            item.name.casefold().startswith(".splicekit-recovery-") for item in parent.iterdir()):
        raise RuntimeError("SpliceKit has a pending installation. Finish recovery in the Patcher before deploying.")


def architectures(path, filetype):
    """Check each thin or universal 64-bit Mach-O slice without invoking developer tools."""
    if not regular(path):
        raise ValueError(f"Unexpected file at {path}")
    with path.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        magic, count = struct.unpack_from(">II", data)
        slices = [(None, 0, len(data))]
        if magic in (0xCAFEBABE, 0xCAFEBABF):
            fmt = ">IIIII" if magic == 0xCAFEBABE else ">IIQQII"
            if not 0 < count <= (len(data) - 8) // struct.calcsize(fmt):
                raise ValueError("Invalid universal binary")
            slices = []
            for index in range(count):
                cpu, _, offset, size, *_ = struct.unpack_from(fmt, data, 8 + index * struct.calcsize(fmt))
                slices.append((cpu, offset, size))
        cpus = set()
        for expected, offset, size in slices:
            if size < 32 or offset + size > len(data):
                raise ValueError("Invalid Mach-O slice")
            magic, cpu, _, kind, commands, length = struct.unpack_from("<IIIIII", data, offset)
            pos = offset + 32
            end = pos + length
            if (magic != 0xFEEDFACF or kind != filetype or end > offset + size or cpu in cpus
                    or expected not in (None, cpu)):
                raise ValueError("Invalid executable or library")
            linked = False
            for _ in range(commands):
                if pos + 8 > end:
                    raise ValueError("Incomplete Mach-O command")
                cmd, size = struct.unpack_from("<II", data, pos)
                if size < 8 or pos + size > end:
                    raise ValueError("Invalid Mach-O command")
                if cmd == 0xC:  # LC_LOAD_DYLIB
                    if size < 24:
                        raise ValueError("Invalid library command")
                    start = pos + struct.unpack_from("<I", data, pos + 8)[0]
                    stop = data.find(b"\0", start, pos + size)
                    if start < pos + 24 or stop < start:
                        raise ValueError("Invalid library name")
                    linked |= data[start:stop] == DEPENDENCY
                pos += size
            if pos != end or (filetype == 2 and not linked):
                raise ValueError(f"Missing SpliceKit dependency in {path}")
            cpus.add(cpu)
        return cpus


def managed_identity(app, *, runnable=False):
    check_parents(app / "Contents/MacOS", app.parent)
    info = app / "Contents/Info.plist"
    executable = app / BINARY
    if app.suffix.lower() != ".app" or not regular(info) or not os.access(executable, os.X_OK):
        raise ValueError(f"Invalid Final Cut Pro app at {app}")
    metadata = plistlib.loads(info.read_bytes())
    if not isinstance(metadata, dict):
        raise ValueError(f"Invalid Info.plist at {app}")
    edition = metadata.get("CFBundleIdentifier")
    if edition not in EDITIONS.values() or metadata.get("CFBundleExecutable") != "Final Cut Pro":
        raise ValueError(f"Unexpected bundle identity at {app}")
    cpus = architectures(executable, 2)  # MH_EXECUTE
    if runnable:
        library = app / FRAMEWORK / "Versions/A/SpliceKit"
        check_parents(library.parent, app)
        host = {"arm64": 0x100000C, "x86_64": 0x1000007}.get(platform.machine())
        if host not in cpus or not cpus.issubset(architectures(library, 6)):  # MH_DYLIB
            raise ValueError(f"Incompatible SpliceKit framework in {app}")
    return (edition, *identity(app), *identity(executable))


def consumers(parent):
    """Return all enhanced editors and active users of shared tools, including renamed copies."""
    result = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,comm="],
                            capture_output=True, text=True, check=True, timeout=5)
    return active_consumers(parent, result.stdout.splitlines())


def shared_tools(parent):
    home = parent.parents[1]
    tools = {parent / "tools", home / SUPPORT / "tools", home / "Library/Caches/SpliceKit/tools"}
    return tools | {folder.resolve() for folder in tools}


def active_consumers(parent, lines):
    roots = {parent, parent.resolve()}
    tools = shared_tools(parent)
    running = {}
    for line in lines:
        fields = line.strip().split(None, 1)
        if len(fields) != 2 or not fields[0].isdigit():
            continue
        executable = Path(fields[1])
        root = next((r for r in roots if r in executable.parents), None)
        pid = int(fields[0])
        if any(folder in executable.parents for folder in tools):
            running[pid] = executable
            continue
        if executable.name == "Final Cut Pro" and executable.parts[-3:] == Path(BINARY).parts and len(executable.parts) > 3:
            app = executable.parents[2]
            if root is None:
                try:
                    managed_identity(app)
                except (OSError, RuntimeError, ValueError, struct.error, plistlib.InvalidFileException):
                    continue  # A stock editor does not consume these tools.
            running[pid] = parent / app.relative_to(root) if root and root in app.parents else app
        elif root is not None:
            # A standalone process can outlive the editor. Keep its executable
            # path so MCP never mistakes a helper PID for the editor to quit.
            first = executable.relative_to(root).parts[0]
            if first.startswith(".SpliceKit-"):
                running[pid] = executable
            elif first.lower().endswith(".app"):
                app = root / first
                if app / FRAMEWORK in executable.parents:
                    running[pid] = executable
                    continue
                try:
                    managed_identity(app)
                except (OSError, RuntimeError, ValueError, struct.error, plistlib.InvalidFileException):
                    continue
                running[pid] = executable
    return running


def matches_consumer(app, path):
    # HFS+ can return decomposed names from directory enumeration even when
    # the process table spells the same app with composed characters.
    actual = identity(app)
    return actual is not None and path is not None and path.parent == app.parent and identity(path) == actual


def select(parent, *, edition="", requested=None, allow_running=False):
    """Choose only an installed copy under this home, before changing any state."""
    check_pending(parent)
    if edition and edition not in EDITIONS:
        raise ValueError("Choose edition standard or creator")
    running = consumers(parent)
    if running and (not allow_running or len(running) != 1):
        raise RuntimeError("Close all enhanced editor copies and active SpliceKit tools before deployment.")
    if requested:
        paths = [Path(requested)]
    elif running:
        paths = list(running.values())
    else:
        paths = [p for p in parent.iterdir() if p.suffix.lower() == ".app" and not p.name.startswith(".")]
    candidates = []
    for path in paths:
        if path.parent != parent or path.name.startswith("."):
            continue
        try:
            stamp = managed_identity(path)
        except (OSError, ValueError, RuntimeError, struct.error, plistlib.InvalidFileException):
            continue
        if not edition or stamp[0] == EDITIONS[edition]:
            candidates.append((path, stamp))
    if len(candidates) != 1 or any(not matches_consumer(candidates[0][0], p) for p in running.values()):
        raise RuntimeError("Cannot identify one managed Final Cut Pro copy. Check the running edition, "
                           "choose an edition explicitly or specify MODDED_APP under ~/Applications/SpliceKit.")
    return (*candidates[0], set(running))


class BusyInstallation(RuntimeError):
    """Once observed, defer the entire remaining transaction until explicit recovery."""


def require_idle(parent, *, restoring_editor=False):
    active = consumers(parent)
    if not active:
        return
    if restoring_editor:
        # Only an empty editor name can be restored alongside unrelated shared
        # tools. A process in the editor, its backup or a staging tree forbids it.
        tools = shared_tools(parent)
        if all(any(folder in path.parents for folder in tools) for path in active.values()):
            return
    raise BusyInstallation("An enhanced editor or shared tool started. Close it and retry.")


def publication_guard(parent, verify_lock):
    pending = parent / PENDING
    directory(pending)
    journal = identity(pending)

    def check(*, restoring_editor=False, retired=None):
        verify_lock()
        check_pending(parent, recovering=retired is None)
        verify_item(retired or pending, journal, None)
        require_idle(parent, restoring_editor=restoring_editor)
    return check


def ready(app, expected, *, runnable=False, recovering=False):
    check_pending(app.parent, recovering=recovering)
    if managed_identity(app, runnable=runnable) != expected:
        raise RuntimeError(f"The managed copy changed at {app}. Select it again.")
    require_idle(app.parent)


def launch(app, expected):
    ready(app, expected, runnable=True)
    return subprocess.run(["/usr/bin/open", str(app)], capture_output=True, text=True, timeout=10)


def media_links(tools):
    for name in MEDIA_HELPERS:
        target = tools / name
        if identity(target) is not None:
            continue
        source = shutil.which(name)
        if source and Path(source).resolve() != target.resolve():
            yield Path(source).absolute(), target


def install_media_helpers(parent):
    parent.mkdir(parents=True, exist_ok=True)
    with install_lock(parent) as verify:
        check_pending(parent)
        if consumers(parent):
            raise RuntimeError("Close enhanced copies and shared tools before installing media helpers.")
        tools = parent / "tools"
        tools.mkdir(exist_ok=True)
        directory(tools)
        for source, target in media_links(tools):
            verify()
            check_pending(parent)
            require_idle(parent)
            try:
                target.symlink_to(source)
            except FileExistsError:
                continue  # A concurrently installed helper takes precedence.


def move(source, target, *, swap=False):
    """A rename must never clobber an unexpected file."""
    if sys.platform == "darwin":
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        if rename(os.fsencode(source), os.fsencode(target), 2 if swap else 4) != 0:  # RENAME_SWAP / RENAME_EXCL
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), str(target))
    elif swap:
        raise OSError(errno.ENOTSUP, "No atomic swap")
    elif identity(target) is not None:
        raise FileExistsError(target)
    else:
        source.rename(target)


def companion_digest(path):
    """Include bundle entries without following media links or bundle symlinks."""
    item = path.lstat()
    if stat.S_ISLNK(item.st_mode):
        return "link:" + os.readlink(path)
    if stat.S_ISDIR(item.st_mode):
        entries = [(child.name, companion_digest(child)) for child in sorted(path.iterdir())]
        return "directory:" + hashlib.sha256(json.dumps(entries).encode()).hexdigest()
    return file_digest(path, (item.st_dev, item.st_ino))


def app_digest(path):
    """Bind a whole revision across renames, including nested replacements and literal links."""
    device = path.lstat().st_dev

    def revision(entry):
        before = entry.lstat()
        if before.st_dev != device:
            raise RuntimeError(f"Cannot replace a mounted item at {entry}")
        if stat.S_ISDIR(before.st_mode):
            content = [(child.name, revision(child)) for child in sorted(entry.iterdir())]
        elif stat.S_ISLNK(before.st_mode):
            content = os.readlink(entry)
        elif stat.S_ISREG(before.st_mode):
            content = file_digest(entry, (device, before.st_ino))
        else:
            raise RuntimeError(f"Unexpected item in editor at {entry}")
        after = entry.lstat()
        if not os.path.samestat(before, after) or before.st_ctime_ns != after.st_ctime_ns:
            raise RuntimeError(f"Editor changed during verification at {entry}")
        # A rename can change ctime. Compare it during a read, never across moves.
        return hashlib.sha256(json.dumps([before.st_ino, before.st_mode, content]).encode()).hexdigest()

    directory(path)
    return "app:" + revision(path)


def verify_item(path, expected, digest):
    read = app_digest if digest and digest.startswith("app:") else companion_digest
    if (identity(path) != expected or
            (digest is not None and (read(path) != digest or identity(path) != expected))):
        raise RuntimeError(f"Destination changed at {path}. Stop and inspect it.")


def fill_vacancy(backup, target, previous, digest, guard, *, editor):
    """Restore only a verified object into its still-empty public name."""
    verify_item(backup, previous, digest)
    verify_item(target, None, None)
    try:
        guard()
    except BusyInstallation:
        if editor:
            guard(restoring_editor=True)
            move(backup, target)
            verify_item(target, previous, digest)
        raise
    move(backup, target)
    verify_item(target, previous, digest)


def replace_item(staged, target, backup, previous, record, guard, *, editor):
    verify_item(staged, record["incoming"], record.get("payload"))
    verify_item(target, previous, record.get("original"))
    if previous is not None:
        guard()
        try:
            move(staged, target, swap=True)
        except OSError as exc:
            if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP):
                raise
        else:
            verify_item(staged, previous, record.get("original"))
            verify_item(target, record["incoming"], record.get("payload"))
            return
        # HFS+ lacks RENAME_SWAP. The recovery directory stays visible across
        # the gap, including if the process stops between these two renames.
        guard()
        move(target, backup)
        verify_item(backup, previous, record.get("original"))
    try:
        guard()
    except BusyInstallation:
        if editor and previous is not None:
            fill_vacancy(backup, target, previous, record["original"], guard, editor=True)
        raise
    move(staged, target)
    verify_item(target, record["incoming"], record.get("payload"))


def file_digest(path, expected):
    """Hash the actual regular file, refusing path substitutions during the read."""
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
        before = os.fstat(file.fileno())
        if not stat.S_ISREG(before.st_mode) or (before.st_dev, before.st_ino) != expected:
            raise RuntimeError(f"File identity changed at {path}")
        digest = hashlib.sha256()
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
        after = os.fstat(file.fileno())
        if identity(path) != expected or before.st_ctime_ns != after.st_ctime_ns:
            raise RuntimeError(f"File changed during verification at {path}")
        return digest.hexdigest()


def write_record(path, data):
    with path.open("xb") as file:
        file.write(data)
        file.flush()
        os.fsync(file.fileno())


class Publication:
    """Stage private siblings. Put the verified app last and retain originals until commit."""

    def __init__(self, parent):
        self.parent = parent
        self.home = parent.parents[1]
        self.folder = Path(tempfile.mkdtemp(prefix=".SpliceKit-deploy-", dir=parent))
        self.folder_identity = identity(self.folder)
        self.items = []
        self.originals = {}
        self.created = []
        self.keep = False
        self.verify_disposal = None

    def directory(self, path):
        if not path.is_relative_to(self.home) or ".." in path.parts:
            raise RuntimeError(f"Unexpected folder {path}")
        if path == self.home:
            return
        self.directory(path.parent)
        if identity(path) is None:
            path.mkdir()
            self.created.append(path)
        directory(path)

    def add(self, target, *, replace=False):
        self.directory(target.parent)
        old = identity(target)
        if old and not replace:
            return None
        if target.parent.stat().st_dev != self.folder.stat().st_dev:
            raise RuntimeError(f"Cannot safely replace across volumes at {target}. Keep the installation and scripts on one volume.")
        if old and old[0] != self.folder.stat().st_dev:
            raise RuntimeError(f"Cannot replace a mounted item at {target}")
        if old and (target.is_symlink() or not (target.is_file() or target.is_dir())):
            raise RuntimeError(f"Unexpected managed item at {target}")
        if old and target.parent == self.parent / "tools":
            self.originals[target] = companion_digest(target)
        slot = self.folder / str(len(self.items))
        slot.mkdir()
        self.items.append((target, old))
        return slot / target.name

    def file(self, source, target, *, replace=False):
        staged = self.add(target, replace=replace)
        if staged is None:
            return
        if source.is_symlink() or (identity(target) and target.is_dir() != source.is_dir()):
            raise RuntimeError(f"Unexpected source or destination type for {target}")
        if source.is_dir():
            shutil.copytree(source, staged, symlinks=True)
        else:
            shutil.copy2(source, staged)

    def companions(self, scripts, tools):
        directory(scripts)
        shared = self.parent / "tools"
        self.directory(shared)
        for tool in tools:
            if not tool.name.endswith(".bundle") and (not regular(tool) or not os.access(tool, os.X_OK)):
                raise RuntimeError(f"Missing executable tool {tool}")
            self.file(tool, shared / tool.name, replace=True)
        for source, target in media_links(shared):
            staged = self.add(target)
            if staged is not None:
                staged.symlink_to(source)
        support = self.home / SUPPORT
        self.directory(support / "plugins")
        self.directory(support / "lua/auto")
        for source in sorted(scripts.rglob("*")):
            relative = source.relative_to(scripts)
            if not any(name.startswith(".") for name in relative.parts) and source.is_file():
                self.file(source, support / "lua" / relative)

    def publish(self, app, expected, signed, verify_lock):
        plan = []
        for index, (target, previous) in enumerate(self.items):
            source = self.folder / str(index) / target.name
            incoming = identity(source)
            if incoming is None or identity(target) != previous:
                raise RuntimeError(f"Missing staged file or changed destination at {target}")
            record = {"name": str(target.relative_to(self.home)), "before": previous, "incoming": incoming}
            if target == app:
                record.update(original=self.originals[app], payload=signed)
            if target.parent == self.parent / "tools":
                record.update(original=self.originals.get(target), payload=companion_digest(source))
            if self.home / SUPPORT / "lua" in target.parents:
                # These are create-only. Keep a separate copy even if the new inode
                # is later changed in place or replaced by an editor's atomic save.
                payload = source.read_bytes()
                record["sha256"] = hashlib.sha256(payload).hexdigest()
                if file_digest(source, incoming) != record["sha256"]:
                    raise RuntimeError(f"Changed script during staging at {source}")
                write_record(source.parent / ".incoming-script", payload)
            plan.append(record)
        self.journal = json.dumps(plan, indent=2).encode()
        write_record(self.folder / "plan.json", self.journal)
        self.journal_identity = identity(self.folder / "plan.json")
        pending = self.parent / PENDING
        verify_lock()
        ready(app, expected)
        move(self.folder, pending)
        self.keep = True
        try:
            guard = publication_guard(self.parent, verify_lock)
            for index, (target, previous) in enumerate(self.items):
                if target == app:
                    verify_lock()
                    ready(app, expected, recovering=True)
                slot = pending / str(index)
                check_parents(target.parent, self.home)
                replace_item(slot / target.name, target, slot / "previous", previous, plan[index],
                             guard, editor=target == app)
            verify_lock()
            check_pending(self.parent, recovering=True)
            if identity(app) != plan[-1]["incoming"] or managed_identity(app, runnable=True)[0] != expected[0]:
                raise RuntimeError("Cannot verify the published edition.")
            retire(self.parent, plan, self.folder, guard, published=True, owner=self)
            self.keep = False
        except BusyInstallation as failure:
            raise RuntimeError(f"{failure} Keep {pending}. After the editors and tools close, "
                               "run make -f Scripts/Makefile recover-deploy before retrying.") from failure
        except BaseException as failure:
            try:
                restore(self.parent, verify_lock, self.folder, owner=self)
                self.keep = False
            except BaseException as recovery:
                raise RuntimeError(f"{failure}. Rollback needs attention. Keep {pending} and run "
                                   f"make -f Scripts/Makefile recover-deploy after closing the editors. {recovery}") from failure
            raise

    def cleanup(self):
        if self.keep:
            return
        if self.verify_disposal is not None:
            self.verify_disposal()
        elif identity(self.parent / PENDING):
            return
        verify_item(self.folder, self.folder_identity, None)
        shutil.rmtree(self.folder)
        for path in reversed(self.created):
            try:
                path.rmdir()  # Never remove a populated directory.
            except OSError:
                pass


def recovery_target(parent, name):
    # A journal can describe only this home's app, its companions or Lua files.
    home = parent.parents[1]
    target = home / name
    if (target.is_relative_to(home) and ".." not in target.parts and not Path(name).is_absolute()
            and ((target.parent == parent and target.suffix.lower() == ".app")
                 or target.parent == parent / "tools" or home / SUPPORT / "lua" in target.parents)):
        check_parents(target.parent, home)
        return target
    raise RuntimeError(f"Unexpected recovery target {name}")


def retire(parent, plan, archive, guard, *, published, owner=None):
    """Recheck both sides after all moves and the captured backups at their disposal names."""
    pending = parent / PENDING
    captured = []
    for index, record in enumerate(plan):
        if "payload" not in record:
            continue  # Scripts have a separate preservation protocol.
        target = recovery_target(parent, record["name"])
        slot = pending / str(index)
        directory(slot)
        old = tuple(record["before"]) if record["before"] else None
        new = tuple(record["incoming"])
        original = record.get("original")
        payload = record["payload"]
        staged = slot / target.name
        backup = slot / "previous"
        if published:
            verify_item(target, new, payload)
            if identity(backup) is not None:
                verify_item(staged, None, None)
                staged = backup
            saved, digest = old, original
        else:
            verify_item(target, old, original)
            verify_item(backup, None, None)
            saved, digest = new, payload
        verify_item(staged, saved, digest)
        captured.append((staged.relative_to(pending), saved, digest, target,
                         new if published else old, payload if published else original))
    journal = identity(pending)
    guard()
    move(pending, archive)

    def verify_archive():
        try:
            verify_item(archive, journal, None)
            if owner is not None:
                verify_item(archive / "plan.json", owner.journal_identity, hashlib.sha256(owner.journal).hexdigest())
            for relative, saved, digest, target, live, revision in captured:
                verify_item(target, live, revision)
                verify_item(archive / relative, saved, digest)
            guard(retired=archive)
        except BaseException as failure:
            # Keep the recovery gate in place on a late edit. Never overwrite a
            # newly created marker or discard the private directory on failure.
            try:
                verify_item(archive, journal, None)
                move(archive, pending)
            except BaseException as conflict:
                raise RuntimeError(f"Keep {archive} and {pending}. {conflict}") from failure
            raise RuntimeError(f"Cleanup stopped. Keep {pending} and run make -f Scripts/Makefile recover-deploy "
                               f"after the editors and tools close. {failure}") from failure

    if owner is None:
        verify_archive()  # Explicit recovery keeps this archive permanently.
    else:
        # Final validation belongs at the point of recursive removal, after
        # either direction of publication. Use the in-memory revisions.
        owner.verify_disposal = verify_archive


def restore(parent, verify_lock, retired=None, *, owner=None):
    """Undo the named promotions, leaving conflicting scripts and the journal intact."""
    verify_lock()
    check_pending(parent, recovering=True)
    if consumers(parent):
        raise RuntimeError("Close all enhanced copies and shared tools before recovery.")
    pending = parent / PENDING
    guard = publication_guard(parent, verify_lock)
    plan_path = pending / "plan.json"
    if not regular(plan_path):
        raise RuntimeError("Unexpected recovery plan. Keep the folder and contact support.")
    contents = plan_path.read_bytes()
    if owner is not None and contents != owner.journal:
        raise RuntimeError("The deployment record changed. Keep the saved files and contact support.")
    plan = json.loads(contents.decode("utf-8"))
    if not isinstance(plan, list) or not plan:
        raise RuntimeError("Incomplete deployment recovery plan")
    scripts = []
    conflicts = []
    for index in reversed(range(len(plan))):
        record = plan[index]
        slot = pending / str(index)
        directory(slot)
        target = recovery_target(parent, record["name"])
        staged, backup = slot / target.name, slot / "previous"
        old = tuple(record["before"]) if record["before"] is not None else None
        new = tuple(record["incoming"])
        actual = identity(target)
        if parent.parents[1] / SUPPORT / "lua" in target.parents:
            if old is not None:
                raise RuntimeError(f"Unexpected script replacement in {plan_path}")
            digest = record.get("sha256")
            if actual is not None:
                if actual != new or not digest or file_digest(target, new) != digest:
                    conflicts.append(str(target))
                    continue
                guard()
                move(target, staged)
            if identity(staged) is not None:
                scripts.append((index, target, staged, new, digest))
            continue
        if actual == old:
            if "payload" in record:
                verify_item(target, old, record.get("original"))
                verify_item(staged, new, record["payload"])
            continue
        if actual != new and actual is not None:
            raise RuntimeError(f"Another item now occupies {target}. Keep the recovery folder and contact support.")
        if actual == new:
            verify_item(target, new, record.get("payload"))
        if old and identity(staged) == old and actual == new:
            verify_item(staged, old, record.get("original"))
            guard()
            move(staged, target, swap=True)
        else:
            if old and identity(backup) != old:
                raise RuntimeError(f"Cannot verify the previous copy of {target}")
            if old:
                verify_item(backup, old, record.get("original"))
            if actual is None:
                verify_item(staged, new, record.get("payload"))
            if actual == new:
                guard()
                move(target, staged)
                verify_item(staged, new, record.get("payload"))
            if old:
                fill_vacancy(backup, target, old, record.get("original"), guard, editor=target.parent == parent)
        verify_item(target, old, record.get("original"))
        if "payload" in record:
            verify_item(staged, new, record["payload"])
    verify_lock()
    check_pending(parent, recovering=True)
    # Recheck after the move as well. An editor can save between verification
    # and rename. Never clean up a changed capture, even after an interruption.
    for index, target, staged, new, digest in scripts:
        if digest and (identity(staged) != new or file_digest(staged, new) != digest):
            if identity(staged) == new and identity(target) is None:
                guard()
                move(staged, target)
            conflicts.append(f"{target} (check {staged} too)")
    if conflicts:
        raise RuntimeError(f"Changed script(s): {', '.join(conflicts)}. Preserve the edits outside the scripts "
                           f"and recovery directories before retrying recovery. Keep {pending}.")
    if retired and scripts:
        # A writer can hold the inode open even after rollback. Retain a link
        # outside automatic cleanup without keeping a second editor bundle.
        copies = parent / (".SpliceKit-deploy-recovered-" + uuid.uuid4().hex)
        copies.mkdir(mode=0o700)
        write_record(copies / "plan.json", plan_path.read_bytes())
        for index, target, staged, new, digest in scripts:
            slot = copies / str(index)
            slot.mkdir()
            os.link(staged, slot / target.name, follow_symlinks=False)
            if identity(slot / target.name) != new or file_digest(staged, new) != digest:
                raise RuntimeError(f"Script changed during rollback. Keep {copies} and {pending} for {target}.")
        print(f"Rolled-back scripts retained at {copies}", file=sys.stderr)
    # Explicit recovery keeps the incoming files for inspection. Never recursively
    # delete a directory read from a journal.
    archive = retired or parent / (".SpliceKit-deploy-recovered-" + uuid.uuid4().hex)
    retire(parent, plan, archive, guard, published=False, owner=owner)
    return archive


def copy_app(app, staged):
    # ditto preserves bundle metadata, extended attributes and quarantine.
    subprocess.run(["/usr/bin/ditto", str(app), str(staged)], check=True, timeout=900)


def remove_bundle(app, relative):
    target = app / relative
    if identity(target) is None:
        return
    check_parents(target, app)
    shutil.rmtree(target)


def prepare_app(app, args):
    contents = app / "Contents"
    framework = app / FRAMEWORK
    check_parents(contents / "Frameworks", app)
    remove_bundle(app, FRAMEWORK)
    resources = framework / "Versions/A/Resources"
    resources.mkdir(parents=True)
    shutil.copy2(args.framework, resources.parent / "SpliceKit")
    shutil.copy2(args.license, resources / "Lua-LICENSE.txt")
    shutil.copytree(args.mixer_resources, resources / "RolesBasedMixer")
    shutil.copy2(args.info, resources / "Info.plist")
    (framework / "Versions/Current").symlink_to("A")
    (framework / "Resources").symlink_to("Versions/Current/Resources")
    (framework / "SpliceKit").symlink_to("Versions/Current/SpliceKit")
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info.update(
        NSSpeechRecognitionUsageDescription="SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.",
        NSCameraUsageDescription="SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro.",
        NSMicrophoneUsageDescription="SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.")
    info.setdefault("NSLocalNetworkUsageDescription",
                    "SpliceKit discovers nearby Vision Pro headsets on your local network to send immersive preview video.")
    services = info.setdefault("NSBonjourServices", [])
    if "_ivtpreviewclient._tcp" not in services:
        services.append("_ivtpreviewclient._tcp")
    plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY, sort_keys=False))

    for retired in ("PlugIns/Codecs/SpliceKitBRAWDecoder.bundle", "PlugIns/FormatReaders/SpliceKitBRAWImport.bundle",
                    "Extensions/SpliceKitBRAWRAWProcessor.appex"):
        remove_bundle(app, "Contents/" + retired)
    plugins = []
    for source, kind in ((args.vp9, "Codecs"), (args.mkv, "FormatReaders")):
        for path in (contents / "PlugIns", contents / "PlugIns" / kind):
            path.mkdir(exist_ok=True)
            directory(path)
        plugin = contents / "PlugIns" / kind / source.name
        remove_bundle(app, plugin.relative_to(app))
        shutil.copytree(source, plugin, symlinks=True)
        plugins.append(plugin)

    tools = {tool.name: tool for tool in args.tool}
    for name in ("parakeet-transcriber", "whisper-transcriber"):
        for config in ("release", "apple/Products/Release", "debug"):
            binary = Path("Tools") / name / ".build" / config / name
            if binary.is_file():
                tools[name] = binary
                shutil.copy2(binary, resources / name)
                for bundle in binary.parent.glob("*.bundle"):
                    if bundle.name not in tools:
                        tools[bundle.name] = bundle
                        shutil.copytree(bundle, resources / bundle.name, symlinks=True)
                break
    return list(tools.values()), plugins


def sign_app(app, plugins, entitlements):
    listing = subprocess.run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
                             capture_output=True, text=True, check=True, timeout=30)
    identities = re.findall(r'\d+\)\s+([A-Fa-f0-9]+)\s+"([^"]+)"', listing.stdout)
    signer = next((key for prefix in ("Apple Development:", "Developer ID Application:", "")
                   for key, name in identities if name.startswith(prefix)), "-")

    def sign(path, entitle=False, runtime=False):
        check_parents(path, app)
        flags = ["--options", "runtime"] if runtime else []
        if entitle:
            flags += ["--entitlements", str(entitlements)]
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", signer, *flags, str(path)],
                       check=True, timeout=180)
        subprocess.run(["/usr/bin/codesign", "--verify", "--verbose", str(path)], check=True, timeout=180)

    for plugin in plugins:
        sign(plugin)
    for relative in ("Contents/Frameworks/ProAppSupport.framework", "Contents/Helpers/RegisterProExtension.app"):
        if identity(app / relative) is not None:
            sign(app / relative, entitle=relative.endswith(".app"))
    sign(app / FRAMEWORK, runtime=True)
    sign(app, entitle=True, runtime=True)


def deploy(parent, args):
    with install_lock(parent) as verify:
        app, expected, _ = select(parent, requested=args.app)
        if args.expected and list(expected) != json.loads(args.expected):
            raise RuntimeError("The selected managed copy changed during the build. Check the edition and retry.")
        ready(app, expected)
        transaction = Publication(parent)
        try:
            staged = transaction.folder / app.name
            transaction.originals[app] = app_digest(app)
            copy_app(app, staged)
            if managed_identity(staged)[0] != expected[0]:
                raise RuntimeError("Unexpected editor edition after copying")
            tools, plugins = prepare_app(staged, args)
            sign_app(staged, plugins, args.entitlements)
            incoming = managed_identity(staged, runnable=True)
            if incoming[0] != expected[0]:
                raise RuntimeError("Unexpected staged edition")
            signed = app_digest(staged)
            transaction.companions(Path("Lua Scripts"), tools)
            try:
                verify_item(app, expected[1:3], transaction.originals[app])
            except (OSError, RuntimeError) as conflict:
                transaction.keep = True
                raise RuntimeError(f"Editor changed during preparation. Keep {app} and {staged}. {conflict}") from conflict
            staged.rename(transaction.add(app, replace=True))
            transaction.publish(app, expected, signed, verify)
            transaction.created.clear()
        finally:
            transaction.cleanup()
        print(f"Deployed and verified {app}")
        if args.launch:
            verify()
            result = launch(app, incoming)
            if result.returncode:
                raise RuntimeError(f"Deployment succeeded but launch failed: {result.stderr.strip()}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    commands.add_parser("helpers")
    commands.add_parser("recover")
    publish = commands.add_parser("deploy")
    publish.add_argument("--launch", action="store_true")
    publish.add_argument("--app", default=os.environ.get("SPLICEKIT_DEPLOY_APP") or os.environ.get("MODDED_APP"))
    publish.add_argument("--expected", default=os.environ.get("SPLICEKIT_DEPLOY_EXPECTED"))
    for name in ("framework", "license", "mixer-resources", "info", "vp9", "mkv", "entitlements"):
        publish.add_argument("--" + name, type=Path, required=True)
    publish.add_argument("--tool", action="append", type=Path, required=True)
    args = parser.parse_args()
    parent = installation()
    try:
        if args.operation == "helpers":
            parent.parent.mkdir(exist_ok=True)
        check_parents(parent.parent, Path.home())
        if args.operation == "helpers":
            install_media_helpers(parent)
        elif args.operation == "recover":
            with install_lock(parent) as verify:
                saved = restore(parent, verify)
                print(f"Previous deployment restored. Kept the recovery files at {saved}.")
        else:
            deploy(parent, args)
    except (OSError, RuntimeError, ValueError, struct.error, subprocess.SubprocessError, plistlib.InvalidFileException) as exc:
        print(f"SpliceKit {args.operation} failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
