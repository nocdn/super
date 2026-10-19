import importlib.util
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "Scripts"
spec = importlib.util.spec_from_file_location("release_notes", SCRIPTS / "release_notes.py")
notes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notes)


class ReleaseNoteTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.previous = Path.cwd()
        os.chdir(self.temp.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Release test")
        self.git("config", "user.email", "release-test@example.invalid")
        self.git("config", "core.hooksPath", "/dev/null")
        Path("app.swift").write_text("original\n")
        self.base = self.commit()

    def tearDown(self):
        os.chdir(self.previous)
        self.temp.cleanup()

    def git(self, *args):
        return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL, text=True).strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Fixture change")
        return self.git("rev-parse", "HEAD")

    def note(self, name="first", text="- Improve the app's menu bar controls.\n"):
        path = Path(f"ReleaseNotes/2026-10-19-{name}.md")
        path.parent.mkdir(exist_ok=True)
        path.write_text(text)
        return path

    def test_missing_note_blocks_changed_push(self):
        Path("app.swift").write_text("changed\n")
        with self.assertRaisesRegex(ValueError, "no new committed"):
            notes.notes_between(self.base, self.commit())

    def test_working_tree_note_does_not_count(self):
        Path("app.swift").write_text("changed\n")
        head = self.commit()
        self.note()
        with self.assertRaisesRegex(ValueError, "no new committed"):
            notes.notes_between(self.base, head)

    def test_first_release_and_multiple_pending_pushes(self):
        self.note()
        first = self.commit()
        self.note("second", "- Fix the recording preview's size.\n")
        second = self.commit()
        self.assertEqual(len(notes.notes_between(notes.EMPTY_TREE, second)), 2)
        self.assertEqual(notes.notes_between(first, second), ["- Fix the recording preview's size."])

    def test_old_notes_cannot_be_reused_or_edited(self):
        old_note = self.note()
        previous = self.commit()
        Path("app.swift").write_text("changed\n")
        with self.assertRaisesRegex(ValueError, "no new committed"):
            notes.notes_between(previous, self.commit())
        old_note.write_text("- Rewrite an already published release note.\n")
        self.note("new")
        with self.assertRaisesRegex(ValueError, "append-only"):
            notes.notes_between(previous, self.commit())

    def test_renaming_old_note_is_rejected(self):
        path = self.note()
        previous = self.commit()
        path.rename(path.with_name("2026-10-19-renamed.md"))
        with self.assertRaisesRegex(ValueError, "append-only"):
            notes.notes_between(previous, self.commit())

    def test_symlink_is_not_a_release_note(self):
        Path("ReleaseNotes").mkdir()
        Path("ReleaseNotes/2026-10-19-symlink.md").symlink_to("../app.swift")
        with self.assertRaisesRegex(ValueError, "regular"):
            notes.notes_between(self.base, self.commit())

    def test_concise_bullets_and_placeholders(self):
        for text in ("# A heading\n", "- TODO describe this release\n", "- " + "x" * 241, "- Valid release note.\n" * 9):
            with self.subTest(text=text[:40]), self.assertRaises(ValueError):
                notes.validate_note("ReleaseNotes/2026-10-19-note.md", text)

    def test_pre_push_checks_committed_ref_and_new_branches(self):
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        Path("app.swift").write_text("changed\n")
        head = self.commit()
        line = f"refs/heads/feature {head} refs/heads/feature {'0' * 40}\n"
        with self.assertRaises(ValueError):
            notes.check_push("origin", [line])
        self.note()
        head = self.commit()
        notes.check_push("origin", [f"refs/heads/feature {head} refs/heads/feature {'0' * 40}\n"])

    def test_tag_pushes_and_deletions_do_not_need_notes(self):
        notes.check_push("origin", [f"refs/tags/v0.0.1 {self.base} refs/tags/v0.0.1 {'0' * 40}\n"])
        notes.check_push("origin", [f"(delete) {'0' * 40} refs/heads/feature {self.base}\n"])


if __name__ == "__main__":
    unittest.main()
