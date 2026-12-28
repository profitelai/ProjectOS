"""File operations for ProjectOS on a NAS. Nothing a person owns is ever erased:
a deleted or replaced file is moved into the share's recycle folder."""
import os
import re
import shutil
import time
import uuid
import zipfile

BIN = "ProjectOS Recycle"
PARTIAL = ".projectos-partial-"
CHUNK = 1024 * 1024
SKIP_IN_SEARCH = {BIN, "node_modules", "#recycle"}


class Refused(Exception):
    """A request that must not be carried out. The text is shown to the user."""


def _inside(path, folder):
    return path == folder or path.startswith(folder + os.sep)


class Roots:
    """The shared folders the app may touch. A virtual path is "Share/folder/file"."""

    def __init__(self, shares):
        self.shares = {name: os.path.realpath(path) for name, path in shares.items()}

    def split(self, virtual):
        parts = virtual.split("/") if virtual and "\0" not in virtual else []
        if not parts or parts[0] not in self.shares or any(p in ("", ".", "..") for p in parts):
            raise Refused("That path is not inside a shared folder.")
        return parts[0], parts[1:]

    def real(self, virtual, follow=True):
        """follow=False is for working on an entry itself, even when it is a link."""
        share, rest = self.split(virtual)
        top = self.shares[share]
        path = os.path.join(top, *rest)
        checked = path if follow or not rest else os.path.dirname(path)
        if not _inside(os.path.realpath(checked), top):
            raise Refused("That path leads outside the shared folders.")
        return path

    def entry(self, virtual):
        """A file or folder that may be moved or removed: never a share or the recycle folder."""
        _, rest = self.split(virtual)
        if not rest or rest == [BIN]:
            raise Refused("A shared folder and the recycle folder stay where they are.")
        path = self.real(virtual, follow=False)
        if not os.path.lexists(path):
            raise Refused(f"{rest[-1]} is no longer there.")
        return path


def _item(name, path):
    try:
        info = os.lstat(path)
    except OSError:
        return None
    is_dir = os.path.isdir(path)
    return {"name": name, "dir": is_dir, "link": os.path.islink(path),
            "size": 0 if is_dir else info.st_size, "modified": int(info.st_mtime)}


def listing(roots, virtual):
    if not virtual:
        found = [_item(name, path) for name, path in roots.shares.items()]
    else:
        folder = roots.real(virtual)
        if not os.path.isdir(folder):
            raise Refused("That folder is no longer there.")
        with os.scandir(folder) as entries:
            found = [_item(e.name, e.path) for e in entries if PARTIAL not in e.name]
    return sorted((i for i in found if i), key=lambda i: (not i["dir"], i["name"].lower()))


def _aside(roots, share, path):
    top = roots.shares[share]
    if os.path.islink(os.path.join(top, BIN)):
        raise Refused(f'"{BIN}" is a link, so nothing was moved. Rename that link first.')
    stamp =time.strftime("%Y-%m-%d %H%M%S") + " " + uuid.uuid4().hex[:6]
    target = os.path.join(top, BIN, stamp, os.path.relpath(path, top))
    os.makedirs(os.path.dirname(target), exist_ok=True)
    shutil.move(path, target)


def _tree_size(path):
    if os.path.islink(path):
        return 0
    if not os.path.isdir(path):
        return os.path.getsize(path)
    total = 0
    for folder, _, names in os.walk(path):
        for name in names:
            full = os.path.join(folder, name)
            if not os.path.islink(full):
                total += os.path.getsize(full)
    return total


class _Transfer:
    def __init__(self, roots, share, move, newer_only, total, progress):
        self.roots, self.share, self.move, self.newer_only = roots, share, move, newer_only
        self.total, self.progress = total, progress
        self.bytes = self.done = self.skipped = 0
        self.errors = []

    def report(self, name, added=0):
        self.bytes += added
        if self.progress:
            self.progress(self.bytes, self.total, name)

    def result(self):
        return {"done": self.done, "skipped": self.skipped, "errors": self.errors}

    def run(self, source, target):
        name = os.path.basename(source)
        try:
            if self.move and not os.path.lexists(target) and self.rename(source, target):
                return
            if os.path.islink(source):
                self.link(source, target)
            elif os.path.isdir(source):
                self.folder(source, target)
            else:
                self.file(source, target)
        except OSError as problem:
            self.errors.append(f"{name}: {problem.strerror or problem}")

    def rename(self, source, target):
        size = _tree_size(source)
        try:
            os.rename(source, target)
        except OSError:
            return False  # another disk: copy, then take the original away
        self.done += 1
        self.report(os.path.basename(target), size)
        return True

    def folder(self, source, target):
        if os.path.islink(target) or (os.path.exists(target) and not os.path.isdir(target)):
            self.errors.append(f"{os.path.basename(target)}: a file or link with that name is in the way")
            return
        os.makedirs(target, exist_ok=True)
        for name in sorted(os.listdir(source)):
            self.run(os.path.join(source, name), os.path.join(target, name))
        if self.move and not os.listdir(source):
            os.rmdir(source)

    def link(self, source, target):
        if os.path.lexists(target):
            self.skipped += 1
            return
        os.symlink(os.readlink(source), target)
        self.done += 1
        if self.move:
            os.unlink(source)

    def file(self, source, target):
        name = os.path.basename(source)
        size = os.path.getsize(source)
        if os.path.isdir(target) and not os.path.islink(target):
            self.errors.append(f"{name}: a folder with that name is in the way")
            return
        exists = os.path.lexists(target)
        # The same file can be reached twice (two shares over one folder): never "move" it onto itself
        if exists and os.path.samestat(os.lstat(target), os.lstat(source)):
            self.skipped += 1
            self.report(name, size)
            return
        if exists and self.newer_only and os.lstat(target).st_mtime >= os.lstat(source).st_mtime:
            self.skipped += 1
            self.report(name, size)
            return
        partial = target + PARTIAL + uuid.uuid4().hex[:8]
        try:
            self.copy_bytes(source, partial, name)
            if exists:
                _aside(self.roots, self.share, target)
            os.rename(partial, target)
        finally:
            if os.path.lexists(partial):
                os.unlink(partial)  # our own half-made copy, not a user's file
        self.done += 1
        if self.move:
            os.unlink(source)

    def copy_bytes(self, source, partial, name):
        copied = 0
        with open(source, "rb") as reader, open(partial, "xb") as writer:
            while chunk := reader.read(CHUNK):
                writer.write(chunk)
                copied += len(chunk)
                self.report(name, len(chunk))
        if copied != os.path.getsize(source):
            raise OSError(0, "the file changed while it was being copied")
        try:
            shutil.copystat(source, partial)
        except OSError:
            info = os.stat(source)
            os.utime(partial, (info.st_atime, info.st_mtime))


def _destination(roots, virtual):
    folder = roots.real(virtual)
    if not os.path.isdir(folder):
        raise Refused("Choose a folder to put the files in.")
    return roots.split(virtual)[0], folder


def transfer(roots, sources, destination, move=False, newer_only=True, progress=None):
    share, folder = _destination(roots, destination)
    pairs = []
    for virtual in sources:
        source = roots.entry(virtual) if move else roots.real(virtual, follow=False)
        target = os.path.join(folder, os.path.basename(source))
        if os.path.realpath(target) == os.path.realpath(source):
            raise Refused("The source and the destination are the same.")
        if os.path.isdir(source) and not os.path.islink(source) and _inside(os.path.realpath(folder), os.path.realpath(source)):
            raise Refused("A folder cannot be put inside itself.")
        pairs.append((source, target))
    job = _Transfer(roots, share, move, newer_only, sum(_tree_size(s) for s, _ in pairs), progress)
    for source, target in pairs:
        job.run(source, target)
    return job.result()


def remove(roots, paths):
    """Moves each item to the recycle folder of its share."""
    checked = []
    for virtual in paths:
        share, rest = roots.split(virtual)
        if rest and rest[0] == BIN:
            raise Refused("The recycle folder is emptied from the NAS itself, not from here.")
        checked.append((share, roots.entry(virtual)))
    for share, path in checked:
        _aside(roots, share, path)
    return len(checked)


def make_folder(roots, parent, name):
    if name in ("", ".", "..", BIN) or "/" in name or "\0" in name:
        raise Refused("That is not a usable folder name.")
    try:
        os.mkdir(os.path.join(roots.real(parent), name))
    except FileExistsError:
        raise Refused(f"{name} already exists.") from None


def _free_name(folder, stem):
    name, number = stem + ".zip", 1
    while os.path.lexists(os.path.join(folder, name)):
        number += 1
        name = f"{stem} ({number}).zip"
    return name


def make_zip(roots, sources, destination):
    _, folder = _destination(roots, destination)
    paths = [roots.real(v, follow=False) for v in sources]
    if not paths:
        raise Refused("Tick something to zip first.")
    name = _free_name(folder, os.path.basename(paths[0]) if len(paths) == 1 else "files")
    archive_path = os.path.join(folder, name)
    handle = open(archive_path, "xb")
    try:
        with handle, zipfile.ZipFile(handle, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as archive:
            for path in paths:
                _add(archive, path, os.path.basename(path), archive_path)
    except BaseException:
        os.unlink(archive_path)  # our own half-made zip
        raise
    return name


def _add(archive, path, name, archive_path):
    if os.path.islink(path) or path == archive_path:
        return  # following a link could pull in files from outside the shares
    if not os.path.isdir(path):
        archive.write(path, name)
        return
    archive.write(path, name)
    for child in sorted(os.listdir(path)):
        _add(archive, os.path.join(path, child), name + "/" + child, archive_path)


def _plain(text):
    return re.sub(r"[\W_]+", "", text.lower())


def _needles(query):
    text = query.strip().lower()
    needles = [_plain(text)]
    domain = re.match(r"^(?:https?://)?(?:www\.)?([a-z0-9-]+)((?:\.[a-z]{2,})+)(?:/.*)?$", text)
    if domain:
        needles = [_plain(domain.group(1) + domain.group(2)), _plain(domain.group(1))]
    return [n for n in needles if n]


def find(roots, query, limit=200, depth=8):
    needles = _needles(query)
    found = []
    for share, top in sorted(roots.shares.items()):
        for folder, names, _ in os.walk(top):
            relative = os.path.relpath(folder, top)
            level = 0 if relative == "." else relative.count(os.sep) + 1
            names[:] = sorted(n for n in names if level < depth and n not in SKIP_IN_SEARCH and n[0] not in ".@")
            for name in names:
                if any(needle in _plain(name) for needle in needles):
                    parts = [share] + ([] if relative == "." else relative.split(os.sep)) + [name]
                    found.append("/".join(parts))
                    if len(found) >= limit:
                        return found
    return found
