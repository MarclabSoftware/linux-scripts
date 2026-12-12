"""Atomically publish a validated firewall cache on a Linux filesystem.

Both Bash entry points hold the writer lock and build a private staging tree on
the target filesystem. After publication the staging path contains the old
generation and belongs to the caller's normal cleanup.
"""

from __future__ import annotations

import argparse
import ctypes
import os
import sys
from pathlib import Path

AT_FDCWD = -100
RENAME_EXCHANGE = 2


def exchange(left: Path, right: Path) -> None:
    """Swap two directory entries in one renameat2 syscall.

    Raises:
        OSError: The filesystem or kernel rejected the exchange.

    """
    rename = ctypes.CDLL(None, use_errno=True).renameat2
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    if rename(AT_FDCWD, os.fsencode(left), AT_FDCWD, os.fsencode(right), RENAME_EXCHANGE):
        raise OSError(ctypes.get_errno(), f"Cannot exchange {left} and {right}")


def sync(path: Path) -> None:
    """Persist file contents or the entries of a directory."""
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_tree(directory: Path) -> None:
    """Sync children before parents and reject links to unmanaged data.

    Raises:
        ValueError: A staged path is a symlink or a special file.

    """
    for entry in directory.iterdir():
        if entry.is_symlink():
            raise ValueError(f"Unexpected staged cache symlink: {entry}")
        if entry.is_dir():
            sync_tree(entry)
        elif entry.is_file():
            sync(entry)
        else:
            raise ValueError(f"Unexpected staged cache entry: {entry}")
    sync(directory)


def migrate(root: Path, active: Path, name: str) -> None:
    """Keep the original family readable while converting its public path to an alias.

    Raises:
        ValueError: The current alias points outside the managed layout.

    """
    public, slot = root / name, active / name
    alias = Path(active.name) / name
    if public.is_symlink():
        if public.readlink() != alias or not slot.is_dir():
            raise ValueError(f"Invalid managed cache alias: {public}")
        return
    public.mkdir(exist_ok=True)
    # The placeholder resolves relative to its final location. A process killed
    # before the exchange can resume here with the original directory still live.
    if not (slot.is_symlink() and slot.readlink() == alias):
        slot.symlink_to(alias)
    sync(active)
    exchange(slot, public)
    sync(root)
    sync(active)


def publish(root: Path, stage: Path, names: list[str]) -> None:
    """Validate the entire stage before migrating or switching the live generation.

    Raises:
        ValueError: The stage is incomplete or a managed path is invalid.

    """
    if names not in (["v4", "v6"], ["raw", "v4", "v6"]):
        raise ValueError(f"Unexpected cache layout: {names}")
    if {entry.name for entry in stage.iterdir()} != set(names) or any(
        not (stage / name).is_dir() or (stage / name).is_symlink() for name in names
    ):
        raise ValueError(f"Incomplete staged generation: {stage}")
    active = root / ".active-generation"
    if active.is_symlink():
        raise ValueError(f"Unexpected cache symlink: {active}")
    active.mkdir(parents=True, exist_ok=True)
    if any(entry.name not in names for entry in active.iterdir()):
        raise ValueError(f"Unexpected entry in managed cache: {active}")
    sync_tree(stage)
    sync(stage.parent)
    for name in names:
        migrate(root, active, name)
    exchange(stage, active)
    sync(root)
    sync(stage.parent)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="live cache root protected by the caller's lock")
    parser.add_argument(
        "stage", type=Path, help="complete private staging directory on the same filesystem"
    )
    parser.add_argument("families", nargs="+", help="expected layout: v4 v6, or raw v4 v6")
    args = parser.parse_args()
    try:
        publish(args.root, args.stage, args.families)
    except (OSError, ValueError) as error:
        sys.exit(str(error))
