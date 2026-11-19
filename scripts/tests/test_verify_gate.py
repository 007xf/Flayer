"""Behaviour of scripts/hooks/commit-msg, the verification stamp gate.

Every case makes a real commit in a throw-away repository with the hook installed, so the gate is
exercised the way git runs it.
"""
from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[1] / "hooks" / "commit-msg"


@unittest.skipUnless(shutil.which("git"), "git is not installed")
class VerifyGateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.repo = Path(self.scratch.name) / "repo"
        self.repo.mkdir()
        self.git("init", "-q", ".")
        self.git("config", "user.name", "Gate Test")
        self.git("config", "user.email", "gate@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        hook = self.repo / ".git" / "hooks" / "commit-msg"
        hook.parent.mkdir(exist_ok=True)
        shutil.copy(HOOK, hook)
        hook.chmod(0o755)
        self.counter = 0

    def git(self, *arguments: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["git", *arguments], cwd=cwd or self.repo, capture_output=True, text=True, check=False)

    def commit(self, message: str, *extra: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        where = cwd or self.repo
        self.counter += 1
        (where / "file.txt").write_text(f"{self.counter}\n", encoding="utf-8")
        self.git("add", "file.txt", cwd=where)
        (where / "message.txt").write_text(message, encoding="utf-8")
        return self.git("commit", "-q", "-F", "message.txt", *extra, cwd=where)

    def log_lines(self) -> list[list[str]]:
        log = self.repo / ".git" / "flayer-verify-gate.log"
        if not log.exists():
            return []
        return [line.split("\t") for line in log.read_text(encoding="utf-8").splitlines()]

    def test_observe_is_the_default_and_never_blocks(self) -> None:
        result = self.commit("Subject only\n")
        self.assertEqual(result.returncode, 0)
        self.assertIn("would be blocked", result.stderr)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0][1:3], ["observe", "would-block"])
        self.assertEqual(lines[0][-1], "Subject only")

    def test_a_stamp_passes_silently_and_is_not_recorded(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        result = self.commit("Subject\n\nVerified: build; 12 tests passed\n\nCo-Authored-By: A <a@example.invalid>\n")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.log_lines(), [])

    def test_none_needs_a_reason(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        for stamp in ("none", "none ()", "none (  )", "none(  )", "none\t()", "none (docs", "NONE", "none   ",
                      "none (()", "none (())", "none ( ( )", "none ( () )", "none ()()"):
            with self.subTest(stamp=stamp):
                state = self.repo / ".git" / "flayer-verify-gate.blocks"
                state.unlink(missing_ok=True)
                self.assertEqual(self.commit(f"Subject\n\nVerified: {stamp}\n").returncode, 1)
        (self.repo / ".git" / "flayer-verify-gate.blocks").unlink(missing_ok=True)
        self.assertEqual(self.commit("Subject\n\nVerified: none (comment only)\n").returncode, 0)
        self.assertEqual(self.commit("Subject\n\nVerified: None (Docs only)\n").returncode, 0)
        self.assertEqual(self.commit("Subject\n\nVerified: none(docs only)\n").returncode, 0)
        self.assertEqual(self.commit("Subject\n\nVerified: none \t (docs only)\n").returncode, 0)
        # The reason needs one character that is neither white space nor a parenthesis; what follows the pair does not matter.
        self.assertEqual(self.commit("Subject\n\nVerified: none (a) b\n").returncode, 0)
        self.assertEqual(self.commit("Subject\n\nVerified: none ((a))\n").returncode, 0)

    def test_trailing_blanks_after_none_are_refused_when_git_leaves_them_in_place(self) -> None:
        # Plain `git commit` strips trailing blanks before the hook runs, so 'none   ' in the case above reaches the hook as
        # 'none'. With --cleanup=verbatim the hook really sees 'Verified: none   ' and its own trim rule has to refuse it.
        self.git("config", "flayer.verifyGate", "enforce")
        for stamp in ("none   ", "None\t "):
            with self.subTest(stamp=stamp):
                self.blocks_file().unlink(missing_ok=True)
                result = self.commit(f"Subject\n\nVerified: {stamp}\n", "--cleanup=verbatim")
                self.assertEqual(result.returncode, 1, f"the hook accepted 'Verified: {stamp}' with the trailing blanks in place: {result.stderr}")
                self.assertIn("needs a reason", result.stderr)
        self.blocks_file().unlink(missing_ok=True)
        # The same text with a reason is fine, trailing blanks and all.
        self.assertEqual(self.commit("Subject\n\nVerified: none (docs only)   \n", "--cleanup=verbatim").returncode, 0)

    def test_a_word_that_only_starts_like_none_is_an_ordinary_stamp(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Subject\n\nVerified: nonexistent-file case reproduced; 4 tests passed\n").returncode, 0)
        # The three phrases of verify-32 S5, and the phrases that the old "first word" rule
        # refused and the new rule accepts ("none" without white space and "(" after it).
        for stamp in ("none of the 12 tests failed", "none-ish edge", "None. ran build",
                      "none.", "none - docs", "none: because", "nonexistent-file case passes",
                      "none of (the) tests failed", "nonet (x)"):
            with self.subTest(stamp=stamp):
                self.blocks_file().unlink(missing_ok=True)
                result = self.commit(f"Subject\n\nVerified: {stamp}\n")
                self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.log_lines(), [])

    def test_empty_and_repeated_stamps_are_refused(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Subject\n\nVerified:   \n").returncode, 1)
        (self.repo / ".git" / "flayer-verify-gate.blocks").unlink()
        self.assertEqual(self.commit("Subject\n\nVerified: a\nVerified: b\n").returncode, 1)

    def test_a_stamp_in_a_comment_or_in_the_appended_diff_does_not_count(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Subject\n\n# Verified: not really\n").returncode, 1)
        (self.repo / ".git" / "flayer-verify-gate.blocks").unlink()
        # A stamp that exists only below the scissors line is dropped with the diff. (The
        # old assertion put "+Verified:" there, which can never match, so it proved nothing.)
        scissors = "Subject\n\n# ------------------------ >8 ------------------------\nVerified: only below the scissors\n"
        self.assertEqual(self.commit(scissors, "--cleanup=scissors").returncode, 1)

    def test_text_below_the_scissors_line_is_dropped_before_the_stamps_are_counted(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        # Without the cut this is two stamps ("more than one"); with it, exactly one.
        message = "Subject\n\nVerified: ran the tests\n# ------------------------ >8 ------------------------\nVerified: inside the diff\n"
        result = self.commit(message, "--cleanup=scissors")
        self.assertEqual((result.returncode, result.stderr, self.log_lines()), (0, "", []))

    def test_a_comment_line_cannot_become_the_subject(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        # Without comment stripping the subject is "# note", the fixup is not recognised and
        # the commit is blocked.
        result = self.commit("# note\nfixup! Earlier\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([(line[2], line[5]) for line in self.log_lines()], [("exempt", "fixup! Earlier")])

    def test_enforce_blocks_twice_then_lets_one_attempt_through_and_records_it(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        third = self.commit("No stamp\n")
        self.assertEqual(third.returncode, 0)
        self.assertIn("let through", third.stderr)
        self.assertEqual([line[2] for line in self.log_lines()], ["blocked", "blocked", "passed-through"])
        self.assertEqual(self.commit("No stamp again\n").returncode, 1, "the count starts again after a pass-through")

    def test_a_valid_stamp_resets_the_block_count(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("Stamped\n\nVerified: unit tests only\n").returncode, 0)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)

    def test_off_does_nothing_and_an_unknown_mode_falls_back_to_observe(self) -> None:
        self.git("config", "flayer.verifyGate", "off")
        result = self.commit("No stamp\n")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.log_lines(), [])
        self.git("config", "flayer.verifyGate", "sometimes")
        result = self.commit("No stamp\n")
        self.assertEqual(result.returncode, 0)
        self.assertIn("unknown mode", result.stderr)
        self.assertEqual(self.log_lines()[0][1:3], ["observe", "would-block"])

    def test_fixup_commits_are_exempt(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("fixup! Earlier subject\n").returncode, 0)

    def test_linked_worktrees_share_the_record_but_count_blocks_separately(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Base\n\nVerified: none (test fixture)\n").returncode, 0)
        other = Path(self.scratch.name) / "other"
        self.assertEqual(self.git("worktree", "add", "-q", str(other), "-b", "other").returncode, 0)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("No stamp\n", cwd=other).returncode, 1)
        self.assertEqual(self.commit("No stamp\n", cwd=other).returncode, 1)
        self.assertEqual(self.commit("No stamp\n", cwd=other).returncode, 0, "the third attempt in that worktree passes through")
        self.assertEqual(self.commit("No stamp\n").returncode, 1, "the main worktree is only at its second block")
        main = self.git("symbolic-ref", "--short", "HEAD").stdout.strip()
        recorded = [(line[3], line[2]) for line in self.log_lines()]
        self.assertEqual(recorded, [(main, "blocked"), ("other", "blocked"), ("other", "blocked"),
                                    ("other", "passed-through"), (main, "blocked")])

    # ---- helpers for the cases below -------------------------------------------------------

    def blocks_file(self) -> Path:
        return self.repo / ".git" / "flayer-verify-gate.blocks"

    def assert_block_count(self, expected: str, when: str) -> None:
        """The counter file must exist and hold `expected`; a missing file is a failure with a message, not an error."""
        counter = self.blocks_file()
        self.assertTrue(counter.is_file(), f"expected the block counter to hold {expected} {when}, but {counter.name} does not exist (the hook reset it)")
        self.assertEqual(counter.read_text(encoding="utf-8").strip(), expected, f"block counter {when}")

    def commit_file(self, name: str, message: str, *extra: str, content: str | None = None) -> subprocess.CompletedProcess[str]:
        (self.repo / name).write_text(content or f"{name}\n", encoding="utf-8")
        self.git("add", name)
        (self.repo / "message.txt").write_text(message, encoding="utf-8")
        return self.git("commit", "-q", "-F", "message.txt", *extra)

    def merge_fixture(self, conflict: bool = False) -> str:
        """Main and a side branch that both moved on; returns the name of the main branch."""
        self.assertEqual(self.commit_file("base.txt", "Base\n\nVerified: none (fixture)\n").returncode, 0)
        main = self.git("symbolic-ref", "--short", "HEAD").stdout.strip()
        self.git("checkout", "-q", "-b", "side")
        self.assertEqual(self.commit_file("clash.txt" if conflict else "side.txt", "Side work\n\nVerified: none (fixture)\n", content="side\n").returncode, 0)
        self.git("checkout", "-q", main)
        self.assertEqual(self.commit_file("clash.txt" if conflict else "main.txt", "Main work\n\nVerified: none (fixture)\n", content="main\n").returncode, 0)
        return main

    # ---- merge commits ---------------------------------------------------------------------

    def test_a_merge_commit_goes_through_in_enforce_mode_and_is_recorded_as_exempt(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.merge_fixture()
        result = self.git("merge", "--no-ff", "-m", "Merge side", "side")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.git("rev-list", "--parents", "-n", "1", "HEAD").stdout.split()), 3, "HEAD is a merge")
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0][1:3], ["enforce", "exempt"])
        self.assertEqual(lines[0][4:], ["merge commit", "Merge side"])
        self.assertFalse(self.blocks_file().exists())

    def test_a_merge_concluded_by_hand_after_a_conflict_is_exempt_too(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.merge_fixture(conflict=True)
        self.assertNotEqual(self.git("merge", "--no-ff", "-m", "Merge side", "side").returncode, 0, "the merge stops on the conflict")
        (self.repo / "clash.txt").write_text("resolved\n", encoding="utf-8")
        self.git("add", "clash.txt")
        (self.repo / "message.txt").write_text("Merge side, conflict resolved\n", encoding="utf-8")
        result = self.git("commit", "-q", "-F", "message.txt")
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = self.log_lines()
        self.assertEqual([(line[2], line[4], line[5]) for line in lines], [("exempt", "merge commit", "Merge side, conflict resolved")])

    def test_the_same_merge_is_recorded_in_observe_mode(self) -> None:
        self.merge_fixture()
        self.assertEqual(self.git("merge", "--no-ff", "-m", "Merge side", "side").returncode, 0)
        lines = self.log_lines()
        self.assertEqual([line[1:3] + line[4:5] for line in lines], [["observe", "exempt", "merge commit"]])

    def test_a_stamped_merge_commit_is_silent(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.merge_fixture()
        result = self.git("merge", "--no-ff", "-m", "Merge side\n\nVerified: none (merged commits carry their own)", "side")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("flayer verify gate", result.stderr)
        self.assertEqual(self.log_lines(), [])

    def test_a_merge_in_a_linked_worktree_is_exempt(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        main = self.merge_fixture()
        other = Path(self.scratch.name) / "linked"
        self.assertEqual(self.git("worktree", "add", "-q", str(other), "-b", "linked", main).returncode, 0)
        result = self.git("merge", "--no-ff", "-m", "Merge side", "side", cwd=other)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([(line[2], line[3], line[4]) for line in self.log_lines()], [("exempt", "linked", "merge commit")])

    def test_an_ordinary_commit_after_a_merge_is_checked_again(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.merge_fixture()
        self.assertEqual(self.git("merge", "--no-ff", "-m", "Merge side", "side").returncode, 0)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)

    # ---- fixup/squash/amend subjects -------------------------------------------------------

    def test_fixup_squash_and_amend_subjects_are_recorded_as_exempt_and_leave_the_counter_alone(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.blocks_file().read_text(encoding="utf-8").strip(), "1")
        for subject in ("fixup! Earlier", "squash! Earlier", "amend! Earlier"):
            with self.subTest(subject=subject):
                result = self.commit(f"{subject}\n")
                self.assertEqual(result.returncode, 0)
                self.assertIn("exempt", result.stderr)
                self.assertEqual(self.blocks_file().read_text(encoding="utf-8").strip(), "1")
        recorded = [(line[2], line[4], line[5]) for line in self.log_lines()]
        self.assertEqual(recorded[0][0], "blocked")
        self.assertEqual(recorded[1:], [("exempt", "fixup/squash commit", "fixup! Earlier"),
                                        ("exempt", "fixup/squash commit", "squash! Earlier"),
                                        ("exempt", "fixup/squash commit", "amend! Earlier")])
        self.assertEqual(self.commit("No stamp\n").returncode, 1, "that is the second block, not the third attempt")
        self.assertEqual(self.commit("No stamp\n").returncode, 0, "and now the pass-through")

    def test_a_fixup_with_a_valid_stamp_is_silent_and_a_fixup_in_observe_mode_is_recorded(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        result = self.commit("fixup! Earlier\n\nVerified: none (typo)\n")
        self.assertEqual((result.returncode, result.stderr, self.log_lines()), (0, "", []))
        self.git("config", "flayer.verifyGate", "observe")
        self.assertEqual(self.commit("squash! Earlier\n").returncode, 0)
        self.assertEqual([line[1:3] + line[4:5] for line in self.log_lines()], [["observe", "exempt", "fixup/squash commit"]])

    def test_a_stamped_exempt_commit_leaves_the_block_counter_as_it_was(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("fixup! Earlier\n\nVerified: none (typo)\n").returncode, 0)
        self.assert_block_count("1", "after a stamped fixup (it must not reset the count)")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assert_block_count("2", "after the next unstamped commit")
        # a stamped merge commit as well
        self.merge_fixture()
        self.blocks_file().write_text("1\n", encoding="utf-8")
        result = self.git("merge", "--no-ff", "-m", "Merge side\n\nVerified: none (merged commits carry their own)", "side")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_block_count("1", "after a stamped merge commit (it must not reset the count)")
        # an ordinary stamped commit does reset it
        self.assertEqual(self.commit("Stamped\n\nVerified: ran the tests\n").returncode, 0)
        self.assertFalse(self.blocks_file().exists(), "an ordinary stamped commit must remove the block counter")

    def test_a_tab_in_the_subject_is_recorded_as_a_space(self) -> None:
        result = self.commit("Sub\tject\twith tabs\n")
        self.assertEqual(result.returncode, 0)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(len(lines[0]), 6, "a tab would add a field to the tab separated record")
        self.assertEqual(lines[0][5], "Sub ject with tabs")

    def test_a_subject_that_only_resembles_a_fixup_is_checked(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("fixup!no space\n").returncode, 1)

    # ---- the counter cannot be stored ------------------------------------------------------

    def test_an_unwritable_counter_lets_the_commit_through_and_says_so(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.blocks_file().mkdir()
        result = self.commit("No stamp\n")
        self.assertEqual(result.returncode, 0)
        self.assertIn("could not be stored", result.stderr)
        lines = self.log_lines()
        self.assertEqual([line[2] for line in lines], ["passed-through"])
        self.assertIn("block count could not be stored", lines[0][4])
        self.assertEqual(self.commit("No stamp\n").returncode, 0, "it never blocks while the counter cannot be kept")
        self.assertTrue(self.blocks_file().is_dir())

    # ---- core.commentChar ------------------------------------------------------------------

    def test_core_comment_char_decides_which_lines_are_comments(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.git("config", "core.commentChar", ";")
        result = self.commit("; a comment first\nSubject\n\n; Verified: fake\n")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.log_lines()[0][5], "Subject", "the comment line is not taken for the subject")
        self.blocks_file().unlink()
        scissors = "Subject\n\n; ------------------------ >8 ------------------------\nVerified: only below the scissors\n"
        self.assertEqual(self.commit(scissors, "--cleanup=scissors").returncode, 1)
        self.blocks_file().unlink()
        self.assertEqual(self.commit("; note\nSubject\n\n; Verified: x\n").returncode, 1,
                         "a line with the comment character is not a stamp")
        self.blocks_file().unlink()
        self.assertEqual(self.commit("; note\nSubject\n\nVerified: x\n; Verified: second\n").returncode, 0,
                         "a real stamp counts and a commented second one does not")
        # Without the cut at the scissors line this would be two stamps.
        both = "Subject\n\nVerified: x\n; ------------------------ >8 ------------------------\nVerified: in the diff\n"
        result = self.commit(both, "--cleanup=scissors")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_with_a_custom_comment_char_a_hash_line_is_ordinary_text_and_cannot_hide_a_stamp(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.git("config", "core.commentChar", ";")
        self.assertEqual(self.commit("Subject\n\n# Verified: x\n").returncode, 1)
        self.blocks_file().unlink()
        self.assertEqual(self.commit("Subject\n\n# ------------------------ >8 ------------------------\nVerified: after\n").returncode, 0,
                         "a hash scissors line is not a scissors line when the comment character is ;")

    def test_auto_and_long_comment_chars_count_as_hash(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        for value in ("auto", "//"):
            with self.subTest(value=value):
                self.git("config", "core.commentChar", value)
                self.blocks_file().unlink(missing_ok=True)
                result = self.commit("Subject\n\n# Verified: fake\n")
                self.assertEqual(result.returncode, 1, result.stderr)

    # ---- message shapes --------------------------------------------------------------------

    def test_a_message_with_crlf_line_endings_and_a_valid_stamp_passes(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        message = "Subject\r\n\r\nVerified: ran the tests\r\n\r\nCo-Authored-By: A <a@example.invalid>\r\n"
        (self.repo / "file.txt").write_text("crlf\n", encoding="utf-8")
        self.git("add", "file.txt")
        (self.repo / "message.txt").write_bytes(message.encode())
        result = self.git("commit", "-q", "-F", "message.txt")
        self.assertEqual((result.returncode, result.stderr, self.log_lines()), (0, "", []))
        (self.repo / "message.txt").write_bytes(b"No stamp\r\n\r\nBody\r\n")
        (self.repo / "file.txt").write_text("crlf2\n", encoding="utf-8")
        self.git("add", "file.txt")
        self.assertEqual(self.git("commit", "-q", "-F", "message.txt").returncode, 1)
        self.assertEqual(self.log_lines()[0][5], "No stamp", "no carriage return in the recorded subject")

    def test_trailing_spaces_after_the_stamp_are_fine(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Subject\n\nVerified: ran the tests   \n").returncode, 0)
        self.assertEqual(self.commit("Subject\n\nVerified: none (docs only) \t \n").returncode, 0)
        self.assertEqual(self.log_lines(), [])

    def test_the_stamp_inside_the_trailer_block_passes(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        before = "Subject\n\nBody text.\n\nVerified: ran the tests\nCo-Authored-By: A <a@example.invalid>\n"
        after = "Subject\n\nBody text.\n\nSigned-off-by: A <a@example.invalid>\nCo-Authored-By: B <b@example.invalid>\nVerified: ran the tests\n"
        for message in (before, after):
            with self.subTest(message=message):
                result = self.commit(message)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.log_lines(), [])

    def test_amending_a_stamped_commit(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        self.assertEqual(self.commit("Subject\n\nVerified: ran the tests\n").returncode, 0)
        kept = self.git("commit", "-q", "--amend", "--no-edit")
        self.assertEqual((kept.returncode, kept.stderr), (0, ""))
        (self.repo / "message.txt").write_text("Subject, reworded\n\nVerified: ran them again\n", encoding="utf-8")
        reworded = self.git("commit", "-q", "--amend", "-F", "message.txt")
        self.assertEqual((reworded.returncode, reworded.stderr), (0, ""))
        (self.repo / "message.txt").write_text("Subject without the stamp\n", encoding="utf-8")
        self.assertEqual(self.git("commit", "-q", "--amend", "-F", "message.txt").returncode, 1)
        self.assertEqual(self.git("log", "-1", "--format=%s").stdout.strip(), "Subject, reworded")

    def test_two_m_paragraphs_are_one_message(self) -> None:
        self.git("config", "flayer.verifyGate", "enforce")
        (self.repo / "file.txt").write_text("m1\n", encoding="utf-8")
        self.git("add", "file.txt")
        ok = self.git("commit", "-q", "-m", "Subject", "-m", "Verified: ran the tests")
        self.assertEqual((ok.returncode, ok.stderr), (0, ""))
        (self.repo / "file.txt").write_text("m2\n", encoding="utf-8")
        self.git("add", "file.txt")
        refused = self.git("commit", "-q", "-m", "Subject", "-m", "A body without a stamp")
        self.assertEqual(refused.returncode, 1)
        self.assertEqual(self.log_lines()[0][5], "Subject")

    def test_a_repository_path_with_spaces(self) -> None:
        spaced = Path(self.scratch.name) / "a dir with spaces" / "my repo"
        spaced.mkdir(parents=True)
        self.repo = spaced
        self.git("init", "-q", ".")
        for key, value in (("user.name", "Gate Test"), ("user.email", "gate@example.invalid"),
                           ("commit.gpgsign", "false"), ("flayer.verifyGate", "enforce")):
            self.git("config", key, value)
        hook = spaced / ".git" / "hooks" / "commit-msg"
        hook.parent.mkdir(exist_ok=True)
        shutil.copy(HOOK, hook)
        hook.chmod(0o755)
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.blocks_file().read_text(encoding="utf-8").strip(), "1")
        self.assertEqual(self.commit("No stamp\n").returncode, 1)
        self.assertEqual(self.commit("No stamp\n").returncode, 0)
        self.assertEqual([line[2] for line in self.log_lines()], ["blocked", "blocked", "passed-through"])
        self.assertEqual(self.commit("Stamped\n\nVerified: ran the tests\n").returncode, 0)

    def test_the_hook_runs_under_the_other_posix_shells(self) -> None:
        shells = [shell for shell in ("/bin/dash", "/bin/bash", "/bin/sh") if Path(shell).exists()]
        for shell in shells:
            with self.subTest(shell=shell):
                hook = self.repo / ".git" / "hooks" / "commit-msg"
                text = HOOK.read_text(encoding="utf-8").split("\n", 1)[1]
                first = f"#!{shell} --posix" if shell.endswith("bash") else f"#!{shell}"
                hook.write_text(first + "\n" + text, encoding="utf-8")
                hook.chmod(0o755)
                self.git("config", "flayer.verifyGate", "enforce")
                self.blocks_file().unlink(missing_ok=True)
                self.assertEqual(self.commit("No stamp\n").returncode, 1)
                self.assertEqual(self.commit("No stamp\n").returncode, 1)
                self.assertEqual(self.commit("No stamp\n").returncode, 0)
                self.assertEqual(self.commit("fixup! x\n").returncode, 0)
                self.assertEqual(self.commit("Fine\n\nVerified: ran the tests\n").returncode, 0)

    # ---- what the gate does not see: the unstamped-commit listing --------------------------

    def test_the_listing_command_shows_exactly_the_commits_without_a_stamp(self) -> None:
        # observe mode: every commit goes through, stamped or not
        self.assertEqual(self.commit("Base\n\nVerified: none (fixture)\n").returncode, 0)
        base = self.git("rev-parse", "HEAD").stdout.strip()
        messages = {
            "stamped plain": "stamped plain\n\nVerified: ran the tests\n",
            "unstamped plain": "unstamped plain\n\nBody only.\n",
            "mentions it mid-line": "mentions it mid-line\n\nThis was Verified: by eye, not stamped.\nAnd Unverified: too.\n",
            "indented mention": "indented mention\n\n    Verified: indented, not a stamp\n",
            "subject mentions": "Verified: is only in the subject\n\nBody.\n",
            "stamped none": "stamped none\n\nVerified: none (docs only)\n",
            "stamped in trailers": "stamped in trailers\n\nBody.\n\nVerified: ran the tests\nCo-Authored-By: A <a@example.invalid>\n",
        }
        for subject, message in messages.items():
            self.assertEqual(self.commit(message).returncode, 0, subject)
        listing = self.git("log", "--format=%h %s", "--invert-grep", "--grep=^Verified:", f"{base}..HEAD")
        self.assertEqual(listing.returncode, 0, listing.stderr)
        listed = {line.split(" ", 1)[1] for line in listing.stdout.splitlines()}
        self.assertEqual(listed, {"unstamped plain", "mentions it mid-line", "indented mention"},
                         "a subject that starts with Verified: counts as a stamp line, like the hook does")
        self.assertEqual(len(listing.stdout.splitlines()), 3)



if __name__ == "__main__":
    unittest.main()
