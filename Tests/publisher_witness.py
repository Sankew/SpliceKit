"""Optional macOS evidence for the real companion replacement in each publisher."""
import errno
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
from typing import NamedTuple


SETUP = "SPLICEKIT_TEST_SETUP_PARENT"
SECOND = "SPLICEKIT_TEST_SECOND_VOLUME"
DEPLOY = "SPLICEKIT_TEST_DEPLOY_PARENT"
FILESYSTEM = "SPLICEKIT_TEST_PUBLISHER_FS"
SWAP, EXCL = 2, 4  # Darwin renamex_np flags
PRIOR = b"prior helper"


def checked_parent(key):
    """The operator supplies a separate, already allocated directory per purpose."""
    if sys.platform != "darwin" or os.environ[FILESYSTEM] not in ("apfs", "hfs"):
        raise AssertionError("Physical publisher checks require macOS and an apfs or hfs binding")
    path = Path(os.environ[key])
    info = path.lstat()
    expected = int(os.environ[key + "_DEVICE"]), int(os.environ[key + "_INODE"])
    if (not path.is_absolute() or not stat.S_ISDIR(info.st_mode) or path.resolve(strict=True) != path
            or (info.st_dev, info.st_ino) != expected):
        raise AssertionError(f"Changed fixture parent for {key}: {path}")
    return path, info


def fixture_directory(key, prefix=None):
    """Keep the compiler and other tests on their original temporary volume."""
    if FILESYSTEM not in os.environ:
        return tempfile.TemporaryDirectory(prefix=prefix, dir=os.environ.get(key) or None)
    parent, info = checked_parent(key)
    folder = tempfile.TemporaryDirectory(prefix=prefix, dir=parent)
    child = Path(folder.name)
    if (child.parent != parent or child.resolve(strict=True) != child or child.lstat().st_dev != info.st_dev
            or not os.path.samestat(info, checked_parent(key)[1])):
        raise AssertionError(f"Unexpected fixture location for {key}: {child}")
    return folder


class Move(NamedTuple):
    source: Path
    target: Path
    flags: int
    rc: int
    error: int


class PublisherWitness:
    """Check the native move sequence while the displaced item is still recoverable."""

    def __init__(self, case, publisher, home, incoming):
        self.case = case
        self.publisher = publisher
        self.key = {"patcher": SETUP, "deploy": DEPLOY}[publisher]
        self.home = home
        self.home_info = home.lstat()
        self.live = home / "Applications/SpliceKit/tools/beat-detector"
        self.incoming = incoming
        self.moves = []
        self.reported = False
        self.prior, _ = self.read(self.live, PRIOR)

    def read(self, path, expected):
        self.case.assertEqual(path.resolve(strict=True), path)
        info = path.lstat()
        self.case.assertTrue(stat.S_ISREG(info.st_mode))
        self.case.assertEqual(info.st_dev, self.home_info.st_dev)
        with path.open("rb") as stream:
            self.case.assertTrue(os.path.samestat(info, os.fstat(stream.fileno())))
            data = stream.read()
        self.case.assertTrue(os.path.samestat(info, path.lstat()))
        self.case.assertEqual(data, expected)
        return info, data

    def record(self, source, target, flags, rc, error):
        """Only a successful move into the public name is a publication boundary."""
        self.case.assertFalse(self.reported)
        move = Move(Path(os.fsdecode(source)), Path(os.fsdecode(target)), flags, rc, error)
        self.moves.append(move)
        self.case.assertLessEqual(len(self.moves), 4, self.moves)
        if rc != 0:
            # Keep the native result even if a subsequent move fails and
            # the transaction never reaches the evidence boundary.
            print(f"\n{self.publisher} renamex_np flags={flags} returned {rc}, errno={error} for {move.target}. "
                  "Exclusive recovery needs a complete receipt.", file=sys.stderr, flush=True)
        return move.target == self.live and rc == 0

    def report(self):
        case, live = self.case, self.live
        parent, info = checked_parent(self.key)
        case.assertEqual(self.home.parent, parent)
        case.assertTrue(os.path.samestat(self.home_info, self.home.lstat()))
        case.assertEqual(self.home_info.st_dev, info.st_dev)
        swap = self.moves[0]
        staged = swap.source
        case.assertEqual((staged.name, swap.target, swap.flags), (live.name, live, SWAP))
        if self.publisher == "patcher":
            case.assertEqual(staged.parent.parent, live.parent.parent)
            case.assertTrue(staged.parent.name.startswith(".SpliceKit-"))
        else:
            case.assertEqual(staged.parent, live.parent.parent / ".SpliceKit-deploy-pending/0")

        recovery = staged
        exclusive = publish = None
        if swap.rc == 0:
            case.assertEqual(self.moves, [Move(staged, live, SWAP, 0, 0)])
            outcome = "swap"
        else:
            case.assertEqual(swap.rc, -1)
            case.assertIn(swap.error, (errno.ENOTSUP, errno.EOPNOTSUPP))
            # Swift parks the incoming item before moving the prior one to
            # its staging name. Deploy uses a separate "previous" slot.
            source = staged
            if self.publisher == "patcher":
                case.assertEqual(len(self.moves), 4)
                source = self.moves[1].target
                case.assertEqual(source.parent, staged.parent)
                case.assertNotEqual(source, staged)
                case.assertEqual(self.moves[1], Move(staged, source, EXCL, 0, 0))
            else:
                case.assertEqual(len(self.moves), 3)
                recovery = staged.with_name("previous")
            case.assertEqual(self.moves[-2:], [Move(live, recovery, EXCL, 0, 0),
                                               Move(source, live, EXCL, 0, 0)])
            exclusive, publish = self.moves[-2].rc, self.moves[-1].rc
            outcome = "fallback"

        current, _ = self.read(live, self.incoming)
        retained, data = self.read(recovery, PRIOR)
        case.assertTrue(os.path.samestat(self.prior, retained))
        case.assertFalse(os.path.samestat(retained, current))
        fs = os.environ[FILESYSTEM]
        receipt = dict(publisher=self.publisher, test=case.id(), fs=fs, outcome=outcome,
                       parent=str(parent), parent_dev=info.st_dev, parent_ino=info.st_ino,
                       home=str(self.home), home_dev=self.home_info.st_dev, home_ino=self.home_info.st_ino,
                       live=str(live), live_dev=current.st_dev, live_ino=current.st_ino,
                       recovery=str(recovery), recovery_dev=retained.st_dev, recovery_ino=retained.st_ino,
                       prior_dev=self.prior.st_dev, prior_ino=self.prior.st_ino,
                       sha256=hashlib.sha256(data).hexdigest(), swap_rc=swap.rc, swap_errno=swap.error,
                       exclusive_rc=exclusive, publish_rc=publish)
        print("\nSPLICEKIT_PUBLISHER " + json.dumps(receipt, separators=(",", ":")), file=sys.stderr, flush=True)
        self.reported = True
        if fs == "hfs" and outcome == "swap":
            print(f"{self.publisher} HFS+ accepted the swap. Native fallback unobserved.", file=sys.stderr, flush=True)

    def check_result(self):
        # Check the expected orientation after returning the real syscall
        # result and letting the publisher complete its own verification.
        self.case.assertTrue(self.reported, f"No native {self.publisher} promotion observed")
        if os.environ[FILESYSTEM] == "apfs":
            self.case.assertEqual(self.moves[0].rc, 0, "Native APFS swap was not observed")
