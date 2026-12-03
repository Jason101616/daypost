#!/usr/bin/env bash

# Fingerprint a journal tree without emitting filenames or content. The walk
# rejects links and special files so a caller can copy the source without
# following an unexpected path or sharing a writable inode with the clone.
localjournal_tree_fingerprint() {
  local root="${1:?source root is required}"
  python3 - "$root" <<'PY'
import hashlib
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
if os.path.realpath(root) != root:
    raise SystemExit("error: read-only clone source path must not contain a symlink")
try:
    root_before = os.lstat(root)
except OSError as error:
    raise SystemExit(f"error: cannot inspect read-only clone source: {error.strerror}")
if stat.S_ISLNK(root_before.st_mode) or not stat.S_ISDIR(root_before.st_mode):
    raise SystemExit("error: read-only clone source must be a non-symlink directory")

digest = hashlib.sha256()
directory_count = 1
file_count = 0
byte_count = 0

def add(kind, relative_path, mode, size=0, content_digest=b""):
    path_bytes = os.fsencode(relative_path)
    digest.update(kind)
    digest.update(len(path_bytes).to_bytes(8, "big"))
    digest.update(path_bytes)
    digest.update(mode.to_bytes(4, "big"))
    digest.update(size.to_bytes(8, "big"))
    digest.update(content_digest)

add(b"D", "", stat.S_IMODE(root_before.st_mode))
for base, directory_names, file_names in os.walk(root, topdown=True, followlinks=False):
    directory_names.sort()
    file_names.sort()
    for name in directory_names:
        path = os.path.join(base, name)
        item = os.lstat(path)
        if stat.S_ISLNK(item.st_mode) or not stat.S_ISDIR(item.st_mode):
            raise SystemExit("error: read-only clone source contains an unsupported directory item")
        relative = os.path.relpath(path, root)
        add(b"D", relative, stat.S_IMODE(item.st_mode))
        directory_count += 1
    for name in file_names:
        path = os.path.join(base, name)
        before = os.lstat(path)
        if stat.S_ISLNK(before.st_mode) or not stat.S_ISREG(before.st_mode):
            raise SystemExit("error: read-only clone source contains an unsupported file item")
        if before.st_nlink != 1:
            raise SystemExit("error: read-only clone source contains a hard-linked regular file")
        flags = os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
        descriptor = os.open(path, flags)
        try:
            opened = os.fstat(descriptor)
            if (opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino):
                raise SystemExit("error: read-only clone source changed during fingerprint")
            content = hashlib.sha256()
            while True:
                chunk = os.read(descriptor, 1024 * 1024)
                if not chunk:
                    break
                content.update(chunk)
            after = os.fstat(descriptor)
        finally:
            os.close(descriptor)
        if (
            after.st_size != before.st_size
            or after.st_mtime_ns != before.st_mtime_ns
            or after.st_ctime_ns != before.st_ctime_ns
        ):
            raise SystemExit("error: read-only clone source changed during fingerprint")
        relative = os.path.relpath(path, root)
        add(
            b"F",
            relative,
            stat.S_IMODE(before.st_mode),
            before.st_size,
            content.digest(),
        )
        file_count += 1
        byte_count += before.st_size

root_after = os.lstat(root)
if (root_after.st_dev, root_after.st_ino) != (root_before.st_dev, root_before.st_ino):
    raise SystemExit("error: read-only clone source root changed during fingerprint")
print(f"{digest.hexdigest()}\t{directory_count}\t{file_count}\t{byte_count}")
PY
}

localjournal_clone_from_read_only_source() {
  local source_root="${1:?source root is required}"
  local destination_root="${2:?destination root is required}"
  local expected_fingerprint="${3:?expected source fingerprint is required}"

  if [[ -e "$destination_root" || -L "$destination_root" ]]; then
    echo "error: refusing to replace an existing clone destination" >&2
    return 2
  fi
  # The helper is intentionally called from negative tests inside `if`.  Do
  # not rely on the caller's `set -e`: errexit is suppressed for every command
  # in a function used as a condition, so each fallible operation must return
  # its failure explicitly.
  python3 - "$source_root" "$destination_root" <<'PY' || return $?
import os
import sys

source = os.path.realpath(sys.argv[1])
destination = os.path.abspath(sys.argv[2])
destination_parent_input = os.path.dirname(destination)
destination_parent = os.path.realpath(destination_parent_input)
if destination_parent != destination_parent_input:
    raise SystemExit("error: clone destination parent must not contain a symlink")
destination = os.path.join(destination_parent, os.path.basename(destination))
try:
    common = os.path.commonpath((source, destination))
except ValueError:
    common = ""
if common == source or common == destination:
    raise SystemExit("error: read-only source and clone destination must be disjoint")
PY

  local current_fingerprint clone_fingerprint
  current_fingerprint="$(localjournal_tree_fingerprint "$source_root")" || return $?
  if [[ "$current_fingerprint" != "$expected_fingerprint" ]]; then
    echo "error: read-only clone source changed before copy" >&2
    return 1
  fi
  mkdir -p "$(dirname "$destination_root")" || return $?
  /usr/bin/ditto "$source_root" "$destination_root" || return $?
  clone_fingerprint="$(localjournal_tree_fingerprint "$destination_root")" || return $?
  if [[ "$clone_fingerprint" != "$expected_fingerprint" ]]; then
    echo "error: task-owned clone does not match the read-only source" >&2
    return 1
  fi
}
