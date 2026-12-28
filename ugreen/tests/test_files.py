import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "server"))
import files  # noqa: E402


def write(path, text="x", mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        handle.write(text)
    if mtime:
        os.utime(path, (mtime, mtime))


def read(path):
    with open(path) as handle:
        return handle.read()


class Base(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.top = os.path.realpath(temp.name)
        self.share = os.path.join(self.top, "share")
        self.other = os.path.join(self.top, "other")
        os.makedirs(self.share)
        os.makedirs(self.other)
        self.roots = files.Roots({"Share": self.share, "Other": self.other})

    def binned(self, root):
        found = []
        for folder, _, names in os.walk(os.path.join(root, files.BIN)):
            found += [read(os.path.join(folder, name)) for name in names]
        return found


class PathTests(Base):
    def test_a_path_inside_a_share_is_accepted(self):
        self.assertEqual(self.roots.real("Share/a/b"), os.path.join(self.share, "a", "b"))

    def test_climbing_out_is_refused(self):
        for bad in ("Share/../other", "Share/..", "../etc", "/etc/passwd", "Nope/a", "", "Share/a\0b"):
            with self.assertRaises(files.Refused, msg=bad):
                self.roots.real(bad)

    def test_a_link_pointing_outside_the_shares_is_refused(self):
        os.symlink("/etc", os.path.join(self.share, "out"))
        with self.assertRaises(files.Refused):
            self.roots.real("Share/out/passwd")

    def test_the_share_itself_cannot_be_moved_or_removed(self):
        with self.assertRaises(files.Refused):
            files.remove(self.roots, ["Share"])
        with self.assertRaises(files.Refused):
            files.transfer(self.roots, ["Share"], "Other", move=True)


class ListTests(Base):
    def test_folders_come_first(self):
        write(os.path.join(self.share, "b.txt"), "12345")
        os.makedirs(os.path.join(self.share, "zeta"))
        listing = files.listing(self.roots, "Share")
        self.assertEqual([i["name"] for i in listing], ["zeta", "b.txt"])
        self.assertEqual(listing[1]["size"], 5)
        self.assertFalse(listing[1]["dir"])

    def test_the_top_level_lists_the_shares(self):
        self.assertEqual([i["name"] for i in files.listing(self.roots, "")], ["Other", "Share"])


class CopyTests(Base):
    def test_copy_keeps_the_original_and_the_tree(self):
        write(os.path.join(self.share, "p", "a.txt"), "one")
        result = files.transfer(self.roots, ["Share/p"], "Other")
        self.assertEqual(read(os.path.join(self.other, "p", "a.txt")), "one")
        self.assertTrue(os.path.exists(os.path.join(self.share, "p", "a.txt")))
        self.assertEqual((result["done"], result["errors"]), (1, []))

    def test_an_older_file_never_replaces_a_newer_one(self):
        write(os.path.join(self.share, "a.txt"), "old", mtime=1_000_000)
        write(os.path.join(self.other, "a.txt"), "new", mtime=2_000_000)
        result = files.transfer(self.roots, ["Share/a.txt"], "Other")
        self.assertEqual(read(os.path.join(self.other, "a.txt")), "new")
        self.assertEqual(result["skipped"], 1)

    def test_a_replaced_file_goes_to_the_recycle_folder(self):
        write(os.path.join(self.share, "a.txt"), "new", mtime=2_000_000)
        write(os.path.join(self.other, "a.txt"), "old", mtime=1_000_000)
        files.transfer(self.roots, ["Share/a.txt"], "Other")
        self.assertEqual(read(os.path.join(self.other, "a.txt")), "new")
        self.assertEqual(self.binned(self.other), ["old"])

    def test_move_takes_the_original_away_only_after_the_copy(self):
        write(os.path.join(self.share, "p", "a.txt"), "one")
        files.transfer(self.roots, ["Share/p"], "Other", move=True)
        self.assertEqual(read(os.path.join(self.other, "p", "a.txt")), "one")
        self.assertFalse(os.path.exists(os.path.join(self.share, "p")))

    def test_a_skipped_file_is_not_lost_by_a_move(self):
        write(os.path.join(self.share, "p", "a.txt"), "old", mtime=1_000_000)
        write(os.path.join(self.other, "p", "a.txt"), "new", mtime=2_000_000)
        files.transfer(self.roots, ["Share/p"], "Other", move=True)
        self.assertEqual(read(os.path.join(self.share, "p", "a.txt")), "old")

    def test_a_folder_cannot_go_into_itself(self):
        os.makedirs(os.path.join(self.share, "p", "q"))
        with self.assertRaises(files.Refused):
            files.transfer(self.roots, ["Share/p"], "Share/p/q")

    def test_copying_onto_itself_is_refused(self):
        write(os.path.join(self.share, "a.txt"))
        with self.assertRaises(files.Refused):
            files.transfer(self.roots, ["Share/a.txt"], "Share")

    def test_links_are_copied_as_links(self):
        write(os.path.join(self.share, "p", "a.txt"))
        os.symlink("a.txt", os.path.join(self.share, "p", "link"))
        files.transfer(self.roots, ["Share/p"], "Other")
        self.assertEqual(os.readlink(os.path.join(self.other, "p", "link")), "a.txt")

    def test_progress_reports_bytes(self):
        write(os.path.join(self.share, "a.txt"), "12345")
        seen = []
        files.transfer(self.roots, ["Share/a.txt"], "Other", progress=lambda *a: seen.append(a))
        self.assertEqual(seen[-1][:2], (5, 5))


class SafetyTests(Base):
    def test_moving_a_file_onto_itself_by_another_path_leaves_it_alone(self):
        write(os.path.join(self.share, "a.txt"), "only one")
        os.link(os.path.join(self.share, "a.txt"), os.path.join(self.other, "a.txt"))
        result = files.transfer(self.roots, ["Share/a.txt"], "Other", move=True, newer_only=False)
        self.assertEqual(read(os.path.join(self.share, "a.txt")), "only one")
        self.assertEqual(read(os.path.join(self.other, "a.txt")), "only one")
        self.assertEqual(result["skipped"], 1)

    def test_a_recycle_folder_that_is_a_link_is_not_used(self):
        write(os.path.join(self.share, "a.txt"))
        os.symlink(self.other, os.path.join(self.share, files.BIN))
        with self.assertRaises(files.Refused):
            files.remove(self.roots, ["Share/a.txt"])
        self.assertTrue(os.path.exists(os.path.join(self.share, "a.txt")))


class RemoveNewZipTests(Base):
    def test_delete_moves_to_the_recycle_folder(self):
        write(os.path.join(self.share, "a.txt"), "keep me")
        files.remove(self.roots, ["Share/a.txt"])
        self.assertFalse(os.path.exists(os.path.join(self.share, "a.txt")))
        self.assertEqual(self.binned(self.share), ["keep me"])

    def test_two_deletes_of_the_same_name_are_both_kept(self):
        for text in ("first", "second"):
            write(os.path.join(self.share, "a.txt"), text)
            files.remove(self.roots, ["Share/a.txt"])
        self.assertEqual(sorted(self.binned(self.share)), ["first", "second"])

    def test_the_recycle_folder_cannot_be_deleted(self):
        write(os.path.join(self.share, "a.txt"))
        files.remove(self.roots, ["Share/a.txt"])
        with self.assertRaises(files.Refused):
            files.remove(self.roots, ["Share/" + files.BIN])

    def test_new_folder_refuses_bad_and_taken_names(self):
        files.make_folder(self.roots, "Share", "fresh")
        self.assertTrue(os.path.isdir(os.path.join(self.share, "fresh")))
        for bad in ("fresh", "a/b", "..", ""):
            with self.assertRaises(files.Refused, msg=bad):
                files.make_folder(self.roots, "Share", bad)

    def test_zip_never_overwrites(self):
        write(os.path.join(self.share, "p", "a.txt"), "one")
        first = files.make_zip(self.roots, ["Share/p"], "Other")
        second = files.make_zip(self.roots, ["Share/p"], "Other")
        self.assertNotEqual(first, second)
        with zipfile.ZipFile(os.path.join(self.other, first)) as archive:
            self.assertEqual(archive.read("p/a.txt"), b"one")


class FindTests(Base):
    def test_capitals_spaces_dashes_and_domains_do_not_matter(self):
        os.makedirs(os.path.join(self.share, "Clients", "Blue Bird"))
        os.makedirs(os.path.join(self.share, "node_modules", "bluebird"))
        for query in ("bluebird", "blue-bird", "https://www.bluebird.ca/page"):
            self.assertEqual(files.find(self.roots, query), ["Share/Clients/Blue Bird"], query)

    def test_an_empty_search_finds_nothing(self):
        self.assertEqual(files.find(self.roots, "  "), [])


if __name__ == "__main__":
    unittest.main()
