"""Optional OpenTimelineIO conversion for SpliceKit. Reads and writes JSON on standard I/O."""

from contextlib import contextmanager, suppress
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile
import xml.etree.ElementTree as ET


def _otio_prepare_for_fcp(timeline):
    """Prepare an OTIO timeline for FCP import.

    - Converts non-title GeneratorReference clips to gaps
    - Preserves title generators (the adapter writes them as <title> elements)
    - Returns the modified timeline (in-place)
    """
    import opentimelineio as otio
    if not isinstance(timeline, otio.schema.Timeline):
        return timeline
    # The FCPXML writer cannot represent notes on containers. Refuse the
    # conversion before handing a silently changed timeline to the editor.
    containers = [timeline.tracks]
    gaps = []
    while containers:
        container = containers.pop()
        if getattr(container, "markers", None):
            raise ValueError("Track and Stack markers cannot be preserved in FCPXML")
        for i, item in enumerate(container):
            if isinstance(item, (otio.schema.Track, otio.schema.Stack)):
                containers.append(item)
            elif (isinstance(item, otio.schema.Clip)
                  and isinstance(item.media_reference, otio.schema.GeneratorReference)
                  and not _otio_is_title_generator_reference(item.media_reference)):
                if getattr(item, "markers", None):
                    raise ValueError(_GENERATOR_MARKER_ERROR)
                gaps.append((container, i, item.source_range))
    # Validate the entire timeline before changing even an earlier clip.
    for container, i, source_range in gaps:
        container[i] = otio.schema.Gap(source_range=source_range)
    return timeline


_GENERATOR_MARKER_ERROR = "Cannot preserve a marker on a non-title generator. Move the marker before importing."


def _otio_is_title_generator_reference(media_reference):
    """Detect title-like GeneratorReference metadata across adapter variants."""
    if isinstance(media_reference, dict):
        kind, parameters = media_reference.get("generator_kind"), media_reference.get("parameters")
    else:
        kind, parameters = media_reference.generator_kind, media_reference.parameters
    if kind in ("Title", "title", "fcpx.title"):
        return True

    # The OTIO bindings use AnyDictionary and AnyVector for these fields.
    if not hasattr(parameters, "get"):
        return False
    return any(value and hasattr(value, "__getitem__") and not hasattr(value, "keys")
               for value in (parameters.get("text_xml"), parameters.get("text_style_def_xml")))


def check_generator_markers(node):
    """Check the same active references as the native reader before adapter fallback."""
    if not isinstance(node, dict):
        return
    if str(node.get("OTIO_SCHEMA", "")).startswith("Clip.") and node.get("markers") not in (None, []):
        refs = node.get("media_references") or {}
        key = node.get("active_media_reference_key")
        ref = (refs.get(key if key is not None else "DEFAULT_MEDIA")
               if refs or key is not None else node.get("media_reference"))
        if (isinstance(ref, dict) and str(ref.get("OTIO_SCHEMA", "")).startswith("GeneratorReference.")
                and not _otio_is_title_generator_reference(ref)):
            raise ValueError(_GENERATOR_MARKER_ERROR)
    if "tracks" in node:
        check_generator_markers(node["tracks"])
    for child in node.get("children") or []:
        check_generator_markers(child)


def _otio_fcpx_adapter_candidates():
    """Return compatible FCPXML adapter names in preference order."""
    import opentimelineio as otio

    preferred = ("fcpxml", "fcpx_xml")
    try:
        available = set(otio.adapters.available_adapter_names())
    except Exception:
        available = set()

    ordered = [name for name in preferred if name in available]
    if ordered:
        return ordered
    return list(preferred)


def _otio_with_fcpx_adapter(operation):
    """Run an OTIO adapter operation against the supported FCPXML adapter names."""
    errors = []
    for adapter_name in _otio_fcpx_adapter_candidates():
        try:
            return operation(adapter_name)
        except Exception as exc:
            errors.append(f"{adapter_name}: {exc}")
    raise RuntimeError("No working FCPXML adapter found (" + "; ".join(errors) + ")")


def _otio_read_fcpx_string(fcpxml_str):
    """Read FCPXML using whichever adapter name is installed."""
    import opentimelineio as otio

    return _otio_with_fcpx_adapter(
        lambda adapter_name: otio.adapters.read_from_string(fcpxml_str, adapter_name)
    )


def _otio_write_fcpx_string(timeline, fcpxml_version=None):
    """Write FCPXML using whichever adapter name is installed.

    The modern PR #7 adapter accepts ``fcpxml_version`` for version-aware
    FCPXML 1.0-1.14 output. Older adapters reject that kwarg, so retry without
    it before moving to the next adapter name.
    """
    import opentimelineio as otio

    def write(adapter_name):
        if fcpxml_version:
            try:
                return otio.adapters.write_to_string(
                    timeline,
                    adapter_name,
                    fcpxml_version=fcpxml_version,
                )
            except TypeError as exc:
                if "fcpxml_version" not in str(exc):
                    raise
        return otio.adapters.write_to_string(timeline, adapter_name)

    return _otio_with_fcpx_adapter(write)


def _otio_fcpxmld_info_path(package_path):
    """Return the FCPXML document entrypoint for a `.fcpxmld` package."""
    from pathlib import Path

    package = Path(package_path)
    if not package.exists():
        raise FileNotFoundError(f"FCPXML package does not exist: '{package}'.")
    if not package.is_dir():
        raise NotADirectoryError(f"FCPXML package path is not a directory: '{package}'.")

    info_path = package / "Info.fcpxml"
    if not info_path.is_file():
        raise FileNotFoundError(f"FCPXML package is missing 'Info.fcpxml': '{package}'.")
    return info_path


def _otio_read_fcpx_document(path):
    """Read a `.fcpxml` document or `.fcpxmld` package entrypoint."""
    from pathlib import Path

    document_path = Path(path)
    if document_path.is_dir() or document_path.suffix.lower() == ".fcpxmld":
        document_path = _otio_fcpxmld_info_path(document_path)

    return document_path.read_text(encoding="utf-8")


def _otio_fcpxml_clean_for_paste(fcpxml_str):
    """Clean FCPXML for FCP's pasteboard import.

    - Strips <library> wrapper (pasteboard merges into active library)
    - Strips standalone <asset-clip> elements at event level (browser clutter)
    """
    # Indentation varies between adapters. A storyline asset-clip can be
    # indented less than a browser asset, or both can share a single line.
    parser = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True, insert_pis=True))
    root = ET.fromstring(fcpxml_str, parser=parser)
    if root.tag != "fcpxml":
        raise ValueError("Expected an FCPXML document")
    changed = False
    for library in root.findall("library"):
        index = list(root).index(library)
        root.remove(library)
        root[index:index] = list(library)
        changed = True
    for event in root.findall("event"):
        for clip in event.findall("asset-clip"):
            event.remove(clip)
            changed = True
    if not changed:
        return fcpxml_str
    return '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n' + ET.tostring(root, encoding="unicode")


def _otio_first_timeline(result):
    """Extract the first Timeline from an OTIO read result."""
    timelines = _otio_all_timelines(result, collection_fallback=False)
    if timelines:
        return timelines[0]
    return result

def _otio_all_timelines(result, collection_fallback=True):
    """Extract all Timelines from an OTIO read result."""
    import opentimelineio as otio
    if isinstance(result, otio.schema.Timeline):
        return [result]
    if isinstance(result, otio.schema.SerializableCollection):
        timelines = []
        if hasattr(result, "find_children"):
            timelines = list(result.find_children(descended_from_type=otio.schema.Timeline))
        if not timelines:
            timelines = [
                child
                for item in result
                for child in _otio_all_timelines(item, collection_fallback=False)
            ]
        if timelines:
            return timelines
        return list(result) if collection_fallback else []
    return [result] if collection_fallback else []

def _otio_timeline_summary(timeline):
    """Build a summary dict for an OTIO timeline."""
    import opentimelineio as otio
    info = {"name": getattr(timeline, "name", "unknown")}
    if isinstance(timeline, otio.schema.Timeline):
        info["tracks"] = len(timeline.tracks)
        info["clips"] = len(list(timeline.find_clips()))
        total_dur = timeline.duration()
        if total_dur and total_dur.value > 0 and total_dur.rate > 0:
            info["duration_seconds"] = round(total_dur.value / total_dur.rate, 3)
    return info


def _otio_detect_rate(timeline):
    """Auto-detect frame rate from an OTIO timeline. Returns 24 as default."""
    import opentimelineio as otio
    raw_rate = 24
    if isinstance(timeline, otio.schema.Timeline):
        for clip in timeline.find_clips():
            if clip.source_range and clip.source_range.duration.rate > 1:
                raw_rate = clip.source_range.duration.rate
                break
        else:
            dur = timeline.duration()
            if dur and dur.rate > 1:
                raw_rate = dur.rate
    return _otio_normalize_rate(raw_rate)


def _otio_normalize_rate(rate):
    """Map common approximate frame rates to exact SMPTE values.

    The FCPXML adapter returns integer rates (29 for 29.97fps) and user input
    may use approximate values (29.97). The EDL adapter needs exact fractional
    rates (30000/1001) for drop-frame timecode support.
    """
    rate_map = {
        23: 24000 / 1001,    # 23.976
        23.98: 24000 / 1001,
        23.976: 24000 / 1001,
        24: 24,
        25: 25,
        29: 30000 / 1001,    # 29.97 (FCPXML adapter returns 29)
        29.97: 30000 / 1001,
        30: 30,
        47: 48000 / 1001,
        47.95: 48000 / 1001,
        48: 48,
        50: 50,
        59: 60000 / 1001,    # 59.94
        59.94: 60000 / 1001,
        60: 60,
    }
    # In particular, do not round 30000/1001 from a modern adapter to 30.
    return rate_map.get(rate, rate)


def file_identity(path, *, links=1):
    """Bind approval to bytes even when an in-place save keeps both file times."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != links:
        raise ValueError(f"Expected a regular file without aliases: {path}")
    digest = hashlib.sha256()
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    with os.fdopen(os.open(path, flags), "rb") as handle:
        opened = os.fstat(handle.fileno())
        if not os.path.samestat(info, opened) or opened.st_size != info.st_size:
            raise ValueError("Output changed before reading its contents")
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    current = path.lstat()
    if (not os.path.samestat(info, current) or current.st_nlink != links or info.st_size != current.st_size
            or info.st_mtime_ns != current.st_mtime_ns or info.st_ctime_ns != current.st_ctime_ns):
        raise ValueError("Output changed while reading its contents")
    return {"device": info.st_dev, "inode": info.st_ino, "size": info.st_size,
            "mtimeNS": info.st_mtime_ns, "ctimeNS": info.st_ctime_ns, "sha256": digest.hexdigest()}


def _rename_exclusive(staged, target):
    """A plain POSIX rename could replace a late file or empty directory."""
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        result = libc.renamex_np(os.fsencode(staged), os.fsencode(target), 4)  # RENAME_EXCL
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        result = libc.renameat2(-100, os.fsencode(staged), -100, os.fsencode(target), 1)  # RENAME_NOREPLACE
    elif os.name == "nt":
        return staged.rename(target)  # Windows rename refuses existing destinations.
    else:
        raise OSError(errno.ENOTSUP, "Exclusive rename unavailable", str(target))
    if result:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(target))


class RetainedOutput(ValueError):
    """Preserve a nested writer's output when unwinding an outer conversion."""


class UnconfirmedPublication(RetainedOutput):
    """A publication may have committed. Preserve both names for inspection."""

    def __init__(self, staged, target):
        super().__init__(json.dumps({
            "status": "error", "uncertain": True, "path": str(target.absolute()),
            "stagingPath": str(staged.absolute()),
            "error": "Cannot verify the new output. Inspect the destination and any retained staging file before continuing.",
        }))


def publish_new_file(staged, target, candidate):
    """Never retry an occupied name or fall back to overwriting it."""
    def check_refusal():
        # A failed syscall with a changed or missing stage can still mean a
        # publication. Never try a second primitive against an unknown entry.
        with suppress(OSError, ValueError):
            if file_identity(staged) == candidate:
                return
        raise UnconfirmedPublication(staged, target)

    unsupported = (errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOSYS, errno.EPERM, errno.EINVAL)
    try:
        os.link(staged, target, follow_symlinks=False)
    except OSError as exc:
        check_refusal()
        if exc.errno not in unsupported:
            raise
        try:
            _rename_exclusive(staged, target)
        except OSError as move:
            check_refusal()
            if move.errno not in unsupported:
                raise
            raise OSError(move.errno, "Exclusive publication unavailable. Choose another volume", str(target)) from move
    else:
        # Linking changes ctime and leaves two names for the same inode. Only
        # drop our private link while both names still identify the candidate.
        try:
            if (not matches_exchanged_file(staged, candidate, links=2)
                    or not os.path.samestat(staged.lstat(), target.lstat())):
                raise UnconfirmedPublication(staged, target)
            staged.unlink()
        except OSError as exc:
            raise UnconfirmedPublication(staged, target) from exc
    if not matches_exchanged_file(target, candidate):
        raise UnconfirmedPublication(staged, target)


def _exchange_files(staged, target):
    """Return zero or errno. Never emulate a swap with ordinary replacement."""
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        result = libc.renamex_np(os.fsencode(staged), os.fsencode(target), 2)  # RENAME_SWAP
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        result = libc.renameat2(-100, os.fsencode(staged), -100, os.fsencode(target), 2)  # RENAME_EXCHANGE
    else:
        return errno.ENOTSUP
    return (ctypes.get_errno() or errno.EIO) if result else 0


def matches_exchanged_file(path, expected, *, links=1):
    # Both renames and link changes can advance ctime. Verify the moved
    # revision using its original inode, length, bytes and mtime.
    try:
        current = file_identity(path, links=links)
    except (OSError, ValueError):
        return False
    return current is not None and all(current[key] == expected[key]
                                       for key in ("device", "inode", "size", "mtimeNS", "sha256"))


def _bundle_revision(root):
    """Compare relative entries without rewriting the timeline's media URLs."""
    entries = {}
    pending = [root]
    while pending:
        path = pending.pop()
        relative = path.relative_to(root)
        info = path.lstat()
        if stat.S_ISDIR(info.st_mode):
            entries[relative] = {"device": info.st_dev, "inode": info.st_ino}
            pending.extend(path.iterdir())
        else:
            stamp = file_identity(path)
            if not stamp:
                raise ValueError(f"Missing bundle member: {path}")
            stamp.pop("ctimeNS")
            entries[relative] = stamp
    if not entries.get(Path("content.otio"), {}).get("size"):
        raise ValueError("The adapter produced no timeline in the bundle")
    current = root.lstat()
    if (current.st_dev, current.st_ino) != (entries[Path(".")]["device"], entries[Path(".")]["inode"]):
        raise ValueError("Timeline bundle changed during verification")
    return entries


def _matches_bundle(root, expected):
    try:
        return _bundle_revision(root) == expected
    except (OSError, ValueError):
        return False


@contextmanager
def staged_output(path, replace_existing=False, *, source=None, receipt=None):
    """Get consent before conversion. Only the final publication sees the approved name."""
    if type(replace_existing) is not bool:
        raise ValueError("replaceExisting must be a Boolean")
    target = Path(path)
    suffix = target.suffix.lower()
    parent = target.parent.stat()
    if any(p.suffix.lower() == ".fcpxmld" for p in (*target.parents, *target.resolve().parents)):
        raise ValueError("Cannot write an adapter output inside an FCPXML package")
    before = file_identity(target)
    if before is not None:
        if not replace_existing or suffix not in (".otio", ".edl", ".aaf", ".fcpxml", ".xml"):
            raise FileExistsError(f"Destination already exists: {target}")
        if source is not None and target.samefile(source):
            raise ValueError("Cannot replace the conversion source")
    if source is not None and Path(source).resolve() in target.resolve().parents:
        raise ValueError("Cannot write inside the conversion source")
    folder = Path(tempfile.mkdtemp(dir=target.parent, prefix=".splicekit-recovery-" if before else ".splicekit-"))
    private = folder.lstat()
    retain = False
    try:
        staged = folder / target.with_suffix(suffix).name
        yield staged
        if not os.path.samestat(parent, target.parent.stat()) or not os.path.samestat(private, folder.lstat()):
            raise ValueError("Destination directory changed during conversion")
        if suffix == ".otiod":
            bundle = _bundle_revision(staged)
            if receipt is not None and "bytes" in receipt:
                if sum(item.get("size", 0) for item in bundle.values()) != receipt["bytes"]:
                    raise ValueError("Incomplete timeline bundle")
            retain = True
            try:
                _rename_exclusive(staged, target)
            except OSError as exc:
                if not _matches_bundle(staged, bundle):
                    raise UnconfirmedPublication(staged, target) from exc
                # No recursive cleanup of a possibly reoccupied directory.
                # Only the unchanged stage and its known members belong to us.
                if os.path.samestat(private, folder.lstat()):
                    for relative, entry in reversed(bundle.items()):
                        with suppress(OSError):
                            member = staged / relative
                            if "size" in entry:
                                member.unlink()
                            else:
                                member.rmdir()
                raise
            if not _matches_bundle(target, bundle):
                raise UnconfirmedPublication(staged, target)
            return
        generated = staged.lstat()
        if not stat.S_ISREG(generated.st_mode) or generated.st_nlink != 1 or not generated.st_size:
            raise ValueError("The adapter produced an empty timeline")
        candidate = file_identity(staged)
        if not candidate or candidate["size"] != generated.st_size:
            raise ValueError("Staged file changed during conversion")

        def discard_candidate():
            # After a publication attempt the folder may now contain other
            # entries. Only the unchanged, privately staged output is ours.
            with suppress(OSError, ValueError):
                if os.path.samestat(private, folder.lstat()) and file_identity(staged) == candidate:
                    staged.unlink()
                    return True
            return False

        if before is None:
            retain = True
            try:
                publish_new_file(staged, target, candidate)
            except OSError:
                discard_candidate()
                raise
            return
        if file_identity(target) != before:
            raise ValueError("Destination changed during conversion")
        # The syscall can displace a different save than the one just checked.
        # Leave that actual entry reachable, even on success for open writers.
        retain = True
        code = _exchange_files(staged, target)
        if code and discard_candidate():
            raise OSError(code, "Cannot safely exchange files. Choose a fresh filename", str(target))
        recovery = str(staged.absolute())
        if code or not matches_exchanged_file(staged, before) or not matches_exchanged_file(target, candidate):
            raise ValueError(json.dumps({"status": "error", "uncertain": True, "fileExchangeVerified": False,
                                         "path": str(target), "recoveryPath": recovery,
                                         "error": "Save conflict. Inspect both files before continuing."}))
        if receipt is not None:
            receipt.update(fileExchangeVerified=True, recoveryPath=recovery)
    except RetainedOutput:
        # The MCP wrapper can itself be staging an adapter publication.
        # Never recursively clean up an uncertain result in that inner call.
        retain = True
        raise
    finally:
        with suppress(OSError):
            if os.path.samestat(private, folder.lstat()):
                if retain:
                    # Never clean up a displaced file or reuse its old name.
                    folder.rmdir()
                else:
                    shutil.rmtree(folder)


def _read_timeline(path, rate=0):
    import opentimelineio as otio

    extension = Path(path).suffix.lower()
    options = {}
    if extension == ".edl":
        options["rate"] = _otio_normalize_rate(rate) if rate > 0 else 24
    elif extension == ".otiod":
        # FCP reads a separate XML file outside the bundle.
        options["absolute_media_reference_paths"] = True
        path = str(Path(path).absolute())
    return otio.adapters.read_from_file(path, **options)


def convert(request):
    import opentimelineio as otio

    path = request.get("path", "")
    rate = request.get("rate") or 0
    extension = Path(path).suffix.lower()
    if request["operation"] == "export":
        source = request["source"]
        publication = {}
        with staged_output(path, request.get("replaceExisting", False), source=source, receipt=publication) as staged:
            timeline = _otio_first_timeline(_otio_read_fcpx_string(_otio_read_fcpx_document(source)))
            options = {"rate": _otio_normalize_rate(rate) if rate > 0 else _otio_detect_rate(timeline)} if extension == ".edl" else {}
            summary = _otio_timeline_summary(timeline)
            otio.adapters.write_to_file(timeline, str(staged), **options)
            size = (sum(item.stat().st_size for item in staged.rglob("*") if item.is_file())
                    if staged.is_dir() else staged.stat().st_size)
            if not size:
                raise ValueError("The adapter produced an empty timeline")
            if extension == ".otiod":
                publication["bytes"] = size
        return {**summary, "status": "ok", "format": extension.lstrip("."), "path": path, "bytes": size, **publication}

    if request["operation"] != "import":
        raise ValueError("Unknown adapter operation")
    if path:
        result = _read_timeline(path, rate)
    else:
        result = otio.adapters.read_from_string(request["otio_json"], "otio_json")
    documents = []
    for timeline in _otio_all_timelines(result):
        try:
            _otio_prepare_for_fcp(timeline)
            xml = _otio_fcpxml_clean_for_paste(_otio_write_fcpx_string(timeline))
            documents.append({"xml": xml, "summary": {**_otio_timeline_summary(timeline), "converter": "python_adapter"}})
        except Exception as exc:
            documents.append({"error": str(exc), "summary": {"name": getattr(timeline, "name", "unknown")}})
    if not documents:
        raise ValueError("No timelines found in the input")
    return documents


def _single_xml(source):
    timelines = _otio_all_timelines(_read_timeline(source), collection_fallback=False)
    if len(timelines) != 1:
        raise ValueError("This menu needs a single timeline. Use import_otio for collections.")
    return _otio_write_fcpx_string(_otio_prepare_for_fcp(timelines[0]))


def convert_file(operation, source, destination, replace_existing=False):
    if operation == "export":
        return convert({"operation": "export", "source": source, "path": destination,
                        "replaceExisting": replace_existing})
    if operation != "import":
        raise ValueError("Unknown adapter operation")
    publication = {}
    with staged_output(destination, replace_existing, source=source, receipt=publication) as staged:
        staged.write_text(_single_xml(source), encoding="utf-8")
    return {"status": "ok", "path": str(destination), **publication}


if __name__ == "__main__":
    try:
        if len(sys.argv) == 1:
            json.dump(convert(json.load(sys.stdin)), sys.stdout)
        elif len(sys.argv) == 4 and sys.argv[1] == "import" and os.environ.get("SPLICEKIT_OTIO_MENU_XML") == "1":
            json.dump({"fcpxml": _single_xml(sys.argv[2])}, sys.stdout)
        elif len(sys.argv) == 4 or (len(sys.argv) == 5 and sys.argv[4] == "--replace-existing"):
            result = convert_file(*sys.argv[1:4], replace_existing=len(sys.argv) == 5)
            if result.get("recoveryPath"):
                json.dump(result, sys.stdout)
        else:
            raise ValueError("Expected JSON on stdin or import/export <source> <destination> [--replace-existing]")
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
