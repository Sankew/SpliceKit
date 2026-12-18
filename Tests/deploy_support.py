"""Data-only Mach-O fixtures. The editor and helper stubs are never executed."""
from pathlib import Path
import importlib.util
import plistlib
import struct


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("developer_deploy", ROOT / "Scripts/deploy.py")
deploy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(deploy)


def universal(filetype=2, linked=(True, True)):
    offset = 8 + 20 * 2
    header = struct.pack(">II", 0xCAFEBABE, 2)
    slices = b""
    for cpu, use_dependency in zip((0x0100000C, 0x01000007), linked):
        name = deploy.DEPENDENCY if use_dependency else b"/usr/lib/libSystem.B.dylib"
        command = struct.pack("<IIIIII", 12, 24 + len(name) + 1, 24, 0, 0, 0) + name + b"\0"
        data = struct.pack("<IIIIIIII", 0xFEEDFACF, cpu, 0, filetype, 1, len(command), 0, 0) + command
        header += struct.pack(">IIIII", cpu, 0, offset, len(data), 0)
        slices += data
        offset += len(data)
    return header + slices


def fixture(app, edition="standard", linked=(True, True)):
    binary = app / deploy.BINARY
    binary.parent.mkdir(parents=True)
    binary.write_bytes(universal(linked=linked))
    binary.chmod(0o700)
    metadata = {"CFBundleIdentifier": deploy.EDITIONS[edition], "CFBundleExecutable": "Final Cut Pro"}
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(metadata))
    library = app / deploy.FRAMEWORK / "Versions/A/SpliceKit"
    library.parent.mkdir(parents=True)
    library.write_bytes(universal(6))
    (app / "prior").write_text("prior installation")
    return binary
