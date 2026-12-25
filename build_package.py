"""Build an Emacs tar from the Makefile allowlist. SPDX-License-Identifier: MIT"""

from pathlib import Path
import sys
import tarfile


def package(destination, sources):
    """Omit local user, group, timestamps, absolute paths and symlinks."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(destination, "w", format=tarfile.USTAR_FORMAT) as archive:
        for path in sorted(sources):
            if path.is_absolute() or ".." in path.parts or path.is_symlink() or not path.is_file():
                raise ValueError(f"Expected a regular package file: {path}")
            entry = tarfile.TarInfo(f"{destination.stem}/{path.as_posix()}")
            entry.size = path.stat().st_size
            entry.mode = 0o755 if path.name == "wa4e-ssh" else 0o644
            with path.open("rb") as source:
                archive.addfile(entry, source)


if __name__ == "__main__":
    package(Path(sys.argv[1]), map(Path, sys.argv[2:]))
