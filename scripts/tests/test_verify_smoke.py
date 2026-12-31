"""The smoke harness of the verify skill must be able to fail.

These cases run .claude/skills/verify/smoke.py against stand-in executables that misbehave in one way
each, and check that the harness reports the failure, exits non-zero and leaves no process behind.
The passing path needs the real application and is exercised by running the skill itself.

The stand-ins are shell scripts. They never open a window, so the window step is exercised everywhere:
the tests put a `launchctl` first in PATH that answers "Aqua" (or something else, for the cases about a
missing graphical session). Signals are simulated in-process by calling the handler (on_signal) from a
subclass at a chosen point; a real signal is only sent in the older tests further down. Two things reach the real preferences folder, both under throw-away names:
the `flayer.system.tests.ui.<hash>` domain of the work directory of a run, and an
`invalid.flayer.smoketest.<random>` domain; every test that creates one removes exactly that one.
"""
from __future__ import annotations

import contextlib
import dis
import hashlib
import io
import importlib.util
import inspect
import json
import os
import plistlib
import pwd
import re
import secrets
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
import zlib
from pathlib import Path
from unittest import mock

SMOKE = Path(__file__).resolve().parents[2] / ".claude" / "skills" / "verify" / "smoke.py"
SWIFT_SUPPORT = Path(__file__).resolve().parents[2] / "Sources" / "Flayer" / "Flayer" / "Model" / "FlayerUITestSupport.swift"
REAL_HOME = Path(pwd.getpwuid(os.getuid()).pw_dir)
PREFERENCES = REAL_HOME / "Library" / "Preferences"

FAKE_FFMPEG = """#!/bin/sh
for last; do :; done
printf 'not really a film' > "$last"
"""

# Answers the headless steps the way a healthy build does; the window behaviour is set per test.
HEALTHY_HEAD = """#!/bin/sh
# Honours FLAYER_UI_TEST_ROOT, like a build with the isolated start.
if [ "$1" = "--version" ]; then echo "Flayer 9.9.9 (build 1)"; exit 0; fi
if [ "$1" = backend ] && [ "$2" = capabilities ]; then
  echo '{"nativeBackend":{"available":true,"library":"/somewhere/libmpv.2.dylib"},"resources":{"commandCatalogCount":3}}'; exit 0
fi
if [ "$1" = backend ] && [ "$2" = inspect ]; then
  frame=""; previous=""
  for argument; do [ "$previous" = "--frame" ] && frame="$argument"; previous="$argument"; done
  if [ -z "$frame" ]; then echo '{"category":"other","error":"missing","ok":false}' >&2; exit 1; fi
  cp "$FAKE_FRAME" "$frame"
  echo '{"duration":8,"position":2,"renderedFrame":true,"renderer":"stand-in","video":{"width":640,"height":360},"tracks":[{"kind":"video","external":false},{"kind":"sub","external":true}]}'
  exit 0
fi
"""

GOOD_STATE = {"isolatedDataRoot": True, "mainWindowVisible": True, "playbackPhase": "playing", "hasMedia": True,
              "engine": "mpv", "nativeRenderedFrames": 9, "playlistCount": 1}


def png(width: int, height: int, value=None) -> bytes:
    """A grey PNG; with value=None the rows hold every byte value (not a flat picture), else one value."""
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    if value is None:
        row = b"\x00" + bytes(index % 256 for index in range(width))
    else:
        row = b"\x00" + bytes([value]) * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(row * height)) + chunk(b"IEND", b""))


def moving_state_script(**override) -> str:
    """Shell loop that rewrites the state file every 0.3 s with a position that grows by one each time."""
    state = dict(GOOD_STATE, position="@POS@")
    state.update(override)
    text = json.dumps(state).replace('"@POS@"', "%s")
    return textwrap.dedent(f"""\
        position=0
        while :; do
          printf '{text}' "$position" > "$FLAYER_UI_STATE_FILE.next"
          mv "$FLAYER_UI_STATE_FILE.next" "$FLAYER_UI_STATE_FILE"
          position=$((position + 1))
          sleep 0.3
        done
        """)


def process_alive(pid: int | str) -> bool:
    return subprocess.run(["ps", "-p", str(pid)], capture_output=True, check=False).returncode == 0


def ps_field(pid: int, field: str) -> str:
    """A `ps` field under the same fixed locale and time zone smoke.py uses (its text is what hold.json records)."""
    environment = dict(os.environ, LC_ALL="en_US.UTF-8", TZ="UTC")
    environment.pop("LANG", None)
    return " ".join(subprocess.run(["ps", "-ww", "-o", f"{field}=", "-p", str(pid)], capture_output=True, text=True, check=False,
                                   env=environment).stdout.split())


def defaults_export(domain: str) -> dict:
    result = subprocess.run(["defaults", "export", domain, "-"], capture_output=True, check=False)
    return plistlib.loads(result.stdout) if result.returncode == 0 and result.stdout.strip() else {}


def remove_domain(domain: str) -> None:
    """Remove one throw-away domain and its plist file; refuses anything that is not a name the tests make."""
    assert re.fullmatch(r"invalid\.flayer\.smoketest\.[0-9a-f]{12}|flayer\.system\.tests\.ui\.[0-9a-f]{24}", domain), domain
    subprocess.run(["defaults", "delete", domain], capture_output=True, check=False)
    (PREFERENCES / f"{domain}.plist").unlink(missing_ok=True)


def load_smoke():
    spec = importlib.util.spec_from_file_location("verify_smoke_under_test", SMOKE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@unittest.skipUnless(SMOKE.is_file(), "the verify skill is not part of this tree")
class SmokeHarnessTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        self.ffmpeg = self.executable("ffmpeg", FAKE_FFMPEG)
        self.frame = self.root / "frame-source.png"
        self.frame.write_bytes(png(640, 360))
        for name, answer in (("aqua", "Aqua"), ("background", "Background")):
            (self.root / name).mkdir()
            self.executable(f"{name}/launchctl", f"#!/bin/sh\necho {answer}\n")
        self.smoke_module = load_smoke()

    # ---- plumbing -------------------------------------------------------------------------------

    def executable(self, name: str, text: str) -> Path:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text), encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def next_work(self) -> Path:
        return self.root / f"work-{len(list(self.root.glob('work-*')))}"

    def environment(self, session: str = "aqua", **extra: str) -> dict[str, str]:
        environment = dict(os.environ, FAKE_FRAME=str(self.frame), PATH=f"{self.root / session}:{os.environ['PATH']}")
        environment.update(extra)
        return environment

    def command(self, binary: Path, work: Path, *extra: str) -> list[str]:
        return [sys.executable, "-I", str(SMOKE), "--binary", str(binary), "--ffmpeg", str(self.ffmpeg), "--work", str(work), *extra]

    def smoke(self, binary: Path, *extra: str, session: str = "aqua", **env: str) -> tuple[subprocess.CompletedProcess[str], dict]:
        work = self.next_work()
        result = subprocess.run(self.command(binary, work, *extra), capture_output=True, text=True, env=self.environment(session, **env),
                                timeout=120, check=False)
        return result, self.summary_of(work)

    @staticmethod
    def summary_of(work: Path) -> dict:
        summary_file = work / "summary.json"
        return json.loads(summary_file.read_text(encoding="utf-8")) if summary_file.exists() else {}

    @staticmethod
    def statuses(summary: dict) -> dict[str, str]:
        return {step["step"]: step["status"] for step in summary.get("steps", [])}

    @staticmethod
    def details(summary: dict) -> dict[str, str]:
        return {step["step"]: step["detail"] for step in summary.get("steps", [])}

    def window_app(self, name: str = "Flayer", before: str = "", **state: object) -> Path:
        """A stand-in that records its pid, runs `before`, then reports a playing state forever."""
        return self.executable(name, HEALTHY_HEAD + 'echo $$ > "$FLAYER_UI_TEST_ROOT/pid"\n' + before + moving_state_script(**state))

    def assert_window_fails(self, binary: Path, expected: str, *extra: str) -> tuple[subprocess.CompletedProcess[str], dict]:
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6", "--gui-seconds", "3", *extra)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["window"], "FAIL", result.stdout)
        self.assertIn(expected, self.details(summary)["window"])
        self.assertNoLeftovers()
        return result, summary

    def assertNoLeftovers(self) -> None:
        for pid_file in self.root.rglob("pid"):
            pid = pid_file.read_text(encoding="utf-8").strip()
            self.assertFalse(process_alive(pid), f"the stand-in {pid} is still running")
        self.assertEqual(list(self.root.rglob("hold.json")), [])

    def suite_of(self, work: Path) -> str:
        return self.smoke_module.defaults_suite(work / "ui-root" / "01 UI隔离数据")

    def plant_suite(self, suite: str) -> None:
        """Make the preferences domain a real isolated start would have left, so that its removal can be seen."""
        self.addCleanup(remove_domain, suite)
        subprocess.run(["defaults", "write", suite, "probe", "-int", "1"], capture_output=True, check=True)
        self.assertTrue((PREFERENCES / f"{suite}.plist").exists() or defaults_export(suite))

    def assertSuiteGone(self, suite: str) -> None:
        self.assertEqual(defaults_export(suite), {})
        self.assertFalse((PREFERENCES / f"{suite}.plist").exists(), f"{suite}.plist is still there")

    # ---- setup errors and the headless steps ----------------------------------------------------

    def test_a_missing_binary_is_a_setup_error(self) -> None:
        result, summary = self.smoke(self.root / "no-such-binary")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(summary, {})

    def test_a_used_work_directory_is_refused(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")
        work = self.root / "used"
        work.mkdir()
        (work / "old.txt").write_text("x", encoding="utf-8")
        result = subprocess.run(self.command(binary, work), capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(sorted(path.name for path in work.iterdir()), ["old.txt"])

    def test_a_work_path_that_is_a_file_is_a_usage_error(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")
        work = self.root / "a-file"
        work.write_text("x", encoding="utf-8")
        result = subprocess.run(self.command(binary, work), capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("not a directory", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(work.read_text(encoding="utf-8"), "x")

    def test_the_default_work_directory_is_under_the_repository_not_the_current_directory(self) -> None:
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        previous = Path.cwd()
        os.chdir(elsewhere)
        self.addCleanup(os.chdir, previous)
        default = self.smoke_module.Smoke.default_work()
        repository = SMOKE.resolve().parents[3]
        self.assertEqual(default.parent, (repository / ".build" / "verify").resolve())
        self.assertEqual(list(elsewhere.iterdir()), [])

    def test_the_stand_in_passes_the_headless_steps(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")
        result, summary = self.smoke(binary)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary), {"version": "ok", "media": "ok", "capabilities": "ok", "inspect": "ok", "refusal": "ok"})
        self.assertIn("not run: window", result.stdout)

    def test_a_wrong_version_line_fails(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD.replace("Flayer 9.9.9 (build 1)", "something else") + "exit 1\n")
        result, summary = self.smoke(binary)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["version"], "FAIL")

    def test_libmpv_not_loading_fails_and_the_window_is_not_opened(self) -> None:
        text = HEALTHY_HEAD.replace('"available":true', '"available":false,"reason":"libmpv could not be initialized"')
        binary = self.executable("Flayer", text + 'echo opened > "$FLAYER_UI_TEST_ROOT/opened"\nexit 0\n')
        result, summary = self.smoke(binary, "--gui")
        self.assertEqual(result.returncode, 1)
        statuses = self.statuses(summary)
        self.assertEqual((statuses["capabilities"], statuses["window"]), ("FAIL", "skip"))
        self.assertIn("libmpv did not load", result.stdout)
        self.assertEqual(list(self.root.rglob("opened")), [])

    def test_libmpv_loaded_from_outside_the_bundle_of_a_packaged_app_fails(self) -> None:
        binary, _ = self.packaged_app("Flayer", "invalid.flayer.smoketest.000000000000", before="", library="/opt/homebrew/lib/libmpv.2.dylib")
        result, summary = self.smoke(binary)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["capabilities"], "FAIL")
        self.assertIn("outside its bundle", self.details(summary)["capabilities"])

    def test_an_empty_command_catalogue_fails(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD.replace('"commandCatalogCount":3', '"commandCatalogCount":0') + "exit 1\n")
        result, summary = self.smoke(binary)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["capabilities"], "FAIL")
        self.assertIn("catalogue is empty", self.details(summary)["capabilities"])

    def test_a_blank_frame_fails(self) -> None:
        self.frame.write_bytes(png(640, 360, value=0x10))
        result, summary = self.smoke(self.executable("Flayer", HEALTHY_HEAD + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["inspect"], "FAIL")
        self.assertIn("blank", result.stdout)

    def test_a_frame_of_the_wrong_size_fails(self) -> None:
        self.frame.write_bytes(png(256, 2))
        result, summary = self.smoke(self.executable("Flayer", HEALTHY_HEAD + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["inspect"], "FAIL")
        self.assertIn("the frame is 256x2, expected 640x360", self.details(summary)["inspect"])

    def test_a_wrong_duration_fails(self) -> None:
        text = HEALTHY_HEAD.replace('"duration":8', '"duration":3')
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("duration 3", self.details(summary)["inspect"])

    def test_a_missing_external_subtitle_fails(self) -> None:
        text = HEALTHY_HEAD.replace('{"kind":"sub","external":true}', '{"kind":"sub","external":false}')
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("external subtitle was not loaded", self.details(summary)["inspect"])

    def test_an_audio_track_in_the_clip_fails(self) -> None:
        text = HEALTHY_HEAD.replace('{"kind":"sub","external":true}', '{"kind":"sub","external":true},{"kind":"audio","external":false}')
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("silent by construction", result.stdout)

    def test_a_missing_file_that_is_accepted_fails(self) -> None:
        text = HEALTHY_HEAD.replace("""echo '{"category":"other","error":"missing","ok":false}' >&2; exit 1""", "echo '{}'; exit 0")
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["refusal"], "FAIL")

    def test_the_structured_error_may_follow_other_lines_on_stderr(self) -> None:
        text = HEALTHY_HEAD.replace("""echo '{"category":"other","error":"missing","ok":false}' >&2; exit 1""",
                                    """echo 'warning: something odd' >&2; echo '{"category":"other","error":"missing","ok":false}' >&2; exit 1""")
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["refusal"], "ok")

    def test_an_unexpected_shape_is_a_failed_step_with_a_summary(self) -> None:
        text = HEALTHY_HEAD.replace('{"available":true,"library":"/somewhere/libmpv.2.dylib"}', '["not","a","table"]')
        result, summary = self.smoke(self.executable("Flayer", text + "exit 1\n"))
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("Traceback", result.stderr)
        self.assertRegex(self.details(summary)["capabilities"], r"^AttributeError: ")

    def test_a_binary_that_cannot_be_executed_is_a_failed_step_with_a_summary(self) -> None:
        binary = self.executable("Flayer", "#!/nonexistent/interpreter\n")
        result, summary = self.smoke(binary)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertRegex(self.details(summary)["version"], r"^(FileNotFoundError|PermissionError|OSError): ")

    def test_a_null_position_is_a_failed_step_not_a_traceback(self) -> None:
        binary = self.window_app()
        text = binary.read_text(encoding="utf-8").replace('"position": %s', '"position": null')
        binary.write_text(text, encoding="utf-8")
        _, summary = self.assert_window_fails(binary, "TypeError")
        self.assertRegex(self.details(summary)["window"], r"^TypeError: [^\n]+$")

    # ---- usage errors -----------------------------------------------------------------------------

    def test_hold_without_gui_is_a_usage_error(self) -> None:
        result, summary = self.smoke(self.executable("Flayer", HEALTHY_HEAD + "exit 1\n"), "--hold")
        self.assertEqual(result.returncode, 2)
        self.assertIn("--hold needs --gui", result.stderr)
        self.assertEqual(summary, {})

    def test_language_and_size_need_surface(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")
        for option in (("--language", "de"), ("--size", "800x600")):
            with self.subTest(option=option):
                result, summary = self.smoke(binary, *option)
                self.assertEqual(result.returncode, 2)
                self.assertIn("only apply to --surface", result.stderr)
                self.assertEqual(summary, {})

    def test_gui_without_a_graphical_session_cannot_do_what_was_asked(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + 'echo opened > "$FLAYER_UI_TEST_ROOT/opened"\nexit 0\n')
        result, summary = self.smoke(binary, "--gui", session="background")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("run without --gui", result.stderr)
        self.assertIn("commit stamp", result.stderr)
        self.assertEqual(self.statuses(summary)["window"], "skip")
        self.assertIn("graphical session", summary["unable"])
        self.assertEqual(list(self.root.rglob("opened")), [])

    def test_a_failed_earlier_step_beats_the_missing_graphical_session(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD.replace("Flayer 9.9.9 (build 1)", "nope") + "exit 1\n")
        result, summary = self.smoke(binary, "--gui", session="background")
        self.assertEqual(result.returncode, 1)

    # ---- the window step --------------------------------------------------------------------------

    def test_a_window_that_never_appears_fails_and_the_process_is_stopped(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + 'echo $$ > "$FLAYER_UI_TEST_ROOT/pid"\nexec sleep 60\n')
        started = time.monotonic()
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "1.5")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["window"], "FAIL")
        self.assertIn("the main window did not happen", result.stdout)
        self.assertLess(time.monotonic() - started, 30)
        self.assertNoLeftovers()

    def test_a_build_without_the_isolated_start_is_never_opened(self) -> None:
        text = HEALTHY_HEAD.replace("FLAYER_UI_TEST_ROOT", "nothing of the kind")
        binary = self.executable("Flayer", text + f'echo opened > "{self.root}/opened"\nexit 0\n')
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "5")
        self.assertEqual(result.returncode, 1)
        self.assertIn("no isolated start", result.stdout)
        self.assertFalse((self.root / "opened").exists())

    def test_an_app_that_exits_at_once_fails(self) -> None:
        result, summary = self.smoke(self.executable("Flayer", HEALTHY_HEAD + "exit 7\n"), "--gui", "--window-timeout", "5")
        self.assertEqual(result.returncode, 1)
        self.assertIn("exited with status 7", result.stdout)
        self.assertEqual(list(self.root.rglob("hold.json")), [])

    def test_a_window_outside_the_isolated_root_fails(self) -> None:
        self.assert_window_fails(self.window_app(isolatedDataRoot=False), "not running on the isolated data root")

    def test_playback_that_does_not_advance_fails(self) -> None:
        state = '{"isolatedDataRoot":true,"mainWindowVisible":true,"playbackPhase":"playing","hasMedia":true,"position":0.2,"engine":"mpv","nativeRenderedFrames":4,"playlistCount":1}'
        binary = self.executable("Flayer", HEALTHY_HEAD + f"echo '{state}' > \"$FLAYER_UI_STATE_FILE\"\nexec sleep 60\n")
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "5", "--gui-seconds", "0.5")
        self.assertEqual(result.returncode, 1)
        self.assertIn("the position advancing by one second did not happen", result.stdout)

    def test_the_window_step_passes_with_a_healthy_stand_in(self) -> None:
        result, summary = self.smoke(self.window_app(), "--gui", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["window"], "ok")
        self.assertIn("engine mpv", self.details(summary)["window"])
        self.assertNoLeftovers()

    def test_an_engine_that_is_not_mpv_fails_and_names_the_value(self) -> None:
        self.assert_window_fails(self.window_app(engine="avfoundation"), "'avfoundation'")

    def test_a_missing_engine_fails_and_names_the_value(self) -> None:
        binary = self.window_app()
        binary.write_text(binary.read_text(encoding="utf-8").replace('"engine": "mpv", ', ""), encoding="utf-8")
        self.assert_window_fails(binary, "None")

    def test_zero_rendered_frames_fail(self) -> None:
        self.assert_window_fails(self.window_app(nativeRenderedFrames=0), "no frame reached the window")

    def test_a_missing_rendered_frame_count_fails(self) -> None:
        binary = self.window_app()
        binary.write_text(binary.read_text(encoding="utf-8").replace('"nativeRenderedFrames": 9, ', ""), encoding="utf-8")
        self.assert_window_fails(binary, "no frame reached the window")

    def test_opengl_errors_of_mpv_fail_although_frames_are_counted(self) -> None:
        line = "[   0.379][e][libmpv_render] after creating texture: OpenGL error INVALID_FRAMEBUFFER_OPERATION."
        binary = self.window_app(before=f"echo '{line}' > \"$FLAYER_MPV_LOG_FILE\"\n")
        self.assert_window_fails(binary, "INVALID_FRAMEBUFFER_OPERATION")

    def test_other_lines_of_the_mpv_log_do_not_fail(self) -> None:
        line = "[   0.378][v][libmpv_render] Testing FBO format rgba16f"
        binary = self.window_app(before=f"echo '{line}' > \"$FLAYER_MPV_LOG_FILE\"\n")
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["window"], "ok")

    def test_a_playlist_that_does_not_hold_one_item_fails(self) -> None:
        self.assert_window_fails(self.window_app(playlistCount=2), "the queue holds 2 items")

    def test_a_failed_playback_phase_fails(self) -> None:
        self.assert_window_fails(self.window_app(playbackPhase="failed"), "playback failed")

    def test_the_app_environment_is_scrubbed_and_isolated(self) -> None:
        before = ('env > "$FLAYER_UI_TEST_ROOT/seen-env.txt"\n'
                  'cat "$FLAYER_UI_TEST_ROOT/01 UI隔离数据/01 设置.json" > "$FLAYER_UI_TEST_ROOT/seen-volume.json"\n')
        binary = self.window_app(before=before)
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6", FLAYER_LEAKED="1", FLAYER_UI_TEST_ROOT="/nonexistent/leak")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        work = Path(summary["stateFile"]).parent
        seen = dict(line.split("=", 1) for line in (work / "ui-root" / "seen-env.txt").read_text(encoding="utf-8").splitlines() if "=" in line)
        self.assertEqual(sorted(key for key in seen if key.startswith("FLAYER_")),
                         ["FLAYER_MPV_LOG_FILE", "FLAYER_UI_STATE_FILE", "FLAYER_UI_TEST_ROOT"])
        self.assertEqual(seen["FLAYER_UI_TEST_ROOT"], str(work / "ui-root"))
        self.assertEqual(seen["FLAYER_UI_STATE_FILE"], str(work / "state.json"))
        self.assertEqual(seen["FLAYER_MPV_LOG_FILE"], str(work / "mpv.log"))
        self.assertEqual(seen["HOME"], str(work / "home"))
        self.assertEqual(seen["CFFIXED_USER_HOME"], str(work / "home"))
        volume = json.loads((work / "ui-root" / "seen-volume.json").read_text(encoding="utf-8"))
        self.assertEqual(volume, {"lastVolume": 0, "rememberVolume": True})
        self.assertEqual(summary["mpvLog"], str(work / "mpv.log"))

    # The stand-in's inspect answer is for an 8 s clip.
    SEEDED = ("--seed", "pages", "--clip-seconds", "8")

    def seeded_app(self, **state: object) -> Path:
        """A stand-in that knows the seed switch and reports a seeded home page with nothing playing."""
        seeded = {"seededPages": True, "homePage": "home", "titlePageOpen": False, "libraryTitleCount": 5,
                  "playbackPhase": "idle", "hasMedia": False, "mainWindowNumber": 7}
        seeded.update(state)
        return self.window_app(before='# FLAYER_UI_TEST_SEED\necho "$# $FLAYER_UI_TEST_SEED $FLAYER_UI_TEST_PAGE" > "$FLAYER_UI_TEST_ROOT/asked"\n'
                                      'test -f "$FLAYER_UI_TEST_ROOT/seed-clip.mkv" || exit 9\n', **seeded)

    def test_a_seeded_window_opens_without_a_file_argument_and_passes_on_the_home_page(self) -> None:
        result, summary = self.smoke(self.seeded_app(), "--gui", *self.SEEDED, "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("sample page home, 5 titles", self.details(summary)["window"])
        self.assertEqual((self.root / "work-0" / "ui-root" / "asked").read_text(encoding="utf-8").strip(), "0 pages home")
        self.assertNoLeftovers()

    def test_a_seeded_window_fails_when_the_app_did_not_fill_it(self) -> None:
        self.assert_window_fails(self.seeded_app(seededPages=False), "did not report", *self.SEEDED)

    def test_a_seeded_window_fails_on_another_page_an_empty_library_or_playback(self) -> None:
        for index, state in enumerate(({"homePage": "recents"}, {"libraryTitleCount": 0}, {"playbackPhase": "playing", "hasMedia": True},
                                       {"titlePageOpen": True})):
            with self.subTest(state=state):
                self.assert_window_fails(self.seeded_app(**state), "sample page 'home' did not happen", *self.SEEDED)

    def test_the_settings_and_detail_pages_must_really_be_open(self) -> None:
        for page in ("settings", "detail"):
            with self.subTest(page=page):
                self.assert_window_fails(self.seeded_app(), f"sample page '{page}' did not happen", *self.SEEDED, "--page", page)

    def test_a_build_without_the_seed_switch_fails_before_it_is_started(self) -> None:
        _, summary = self.assert_window_fails(self.window_app(), "cannot fill the window", *self.SEEDED)
        self.assertEqual(list(self.root.rglob("pid")), [], summary)

    def test_seed_needs_gui_and_page_needs_seed(self) -> None:
        for extra, message in ((["--seed", "pages"], "--seed needs --gui"), (["--gui", "--page", "home"], "--page needs --seed")):
            with self.subTest(extra=extra):
                result, _ = self.smoke(self.window_app(), *extra)
                self.assertEqual(result.returncode, 2)
                self.assertIn(message, result.stderr)

    def test_hold_with_a_failing_window_step_leaves_no_process_and_no_hold_file(self) -> None:
        binary = self.window_app(engine="other")
        result, summary = self.smoke(binary, "--gui", "--hold", "--window-timeout", "6", "--gui-seconds", "3")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["window"], "FAIL")
        self.assertNoLeftovers()

    def test_hold_leaves_the_process_and_release_stops_it(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + moving_state_script())
        result, summary = self.smoke(binary, "--gui", "--hold", "--window-timeout", "5")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        work = next(self.root.glob("work-*"))
        held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(held["pid"])], capture_output=True, check=False))
        self.assertTrue(held["start"])
        self.assertEqual(held["start"], ps_field(held["pid"], "lstart"))
        self.assertTrue(process_alive(held["pid"]), "the held process is gone")
        released = subprocess.run([sys.executable, "-I", str(SMOKE), "--release", str(work)], capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
        self.assertFalse(process_alive(held["pid"]))
        self.assertFalse((work / "hold.json").exists())

    # ---- signals ----------------------------------------------------------------------------------

    def test_a_termination_signal_during_the_window_step_stops_the_app_and_cleans_up(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            with self.subTest(signal=signum.name):
                binary = self.executable(f"Flayer-{signum.name}", HEALTHY_HEAD + 'echo $$ > "$FLAYER_UI_TEST_ROOT/pid"\nexec sleep 60\n')
                work = self.next_work()
                suite = self.suite_of(work)
                self.plant_suite(suite)
                process = subprocess.Popen(self.command(binary, work, "--gui", "--window-timeout", "30"), stdout=subprocess.PIPE,
                                           stderr=subprocess.PIPE, text=True, env=self.environment())
                self.addCleanup(lambda p=process: p.kill() if p.poll() is None else None)
                pid_file = work / "ui-root" / "pid"
                deadline = time.monotonic() + 30
                while not pid_file.exists() and time.monotonic() < deadline:
                    time.sleep(0.1)
                self.assertTrue(pid_file.exists(), "the stand-in never started")
                time.sleep(0.5)
                pid = pid_file.read_text(encoding="utf-8").strip()
                self.assertTrue(process_alive(pid))
                process.send_signal(signum)
                out, err = process.communicate(timeout=60)
                self.assertEqual(process.returncode, 2, out + err)
                self.assertIn(f"interrupted by {signum.name}", out)
                self.assertFalse(process_alive(pid), "the app is still running")
                self.assertFalse((work / "hold.json").exists())
                self.assertSuiteGone(suite)
                summary = self.summary_of(work)
                self.assertEqual(summary.get("interrupted"), signum.name)

    # ---- release ----------------------------------------------------------------------------------

    def release(self, record: object, *, work: Path | None = None) -> tuple[subprocess.CompletedProcess[str], Path]:
        work = work or self.next_work()
        work.mkdir(parents=True)
        (work / "hold.json").write_text(json.dumps(record), encoding="utf-8")
        result = subprocess.run([sys.executable, "-I", str(SMOKE), "--release", str(work)], capture_output=True, text=True, timeout=60, check=False)
        return result, work

    def sentinel(self) -> subprocess.Popen:
        """An unrelated live process of this user (it must survive every refused release)."""
        process = subprocess.Popen(["/bin/sleep", "60"], start_new_session=True)
        self.addCleanup(lambda: (process.kill(), process.wait()))
        return process

    def test_release_refuses_forged_records_without_signalling_anything(self) -> None:
        other = self.sentinel()
        start = ps_field(other.pid, "lstart")
        forged = {
            "pid -1": {"pid": -1, "binary": "/bin/sleep", "start": start},
            "pid 0": {"pid": 0, "binary": "/bin/sleep", "start": start},
            "pid 1": {"pid": 1, "binary": "/bin/sleep", "start": start},
            "pid true": {"pid": True, "binary": "/bin/sleep", "start": start},
            "pid text": {"pid": str(other.pid), "binary": "/bin/sleep", "start": start},
            "empty binary": {"pid": other.pid, "binary": "", "start": start},
            "relative binary": {"pid": other.pid, "binary": "sleep", "start": start},
            "no start time": {"pid": other.pid, "binary": "/bin/sleep"},
            "empty start time": {"pid": other.pid, "binary": "/bin/sleep", "start": " "},
            "not an object": [other.pid],
        }
        for name, record in forged.items():
            with self.subTest(record=name):
                result, work = self.release(record)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn("nothing was signalled", result.stderr)
                self.assertFalse((work / "hold.json").exists())
                self.assertIsNone(other.poll(), "an unrelated process was signalled")

    def test_release_validation_happens_before_any_signal_is_sent(self) -> None:
        smoke = self.smoke_module
        for pid in (-1, 0, 1):
            with self.subTest(pid=pid), tempfile.TemporaryDirectory() as directory:
                work = Path(directory)
                (work / "hold.json").write_text(json.dumps({"pid": pid, "binary": "/bin/sleep", "start": "x"}), encoding="utf-8")
                with mock.patch.object(smoke, "signal_app") as signalled, mock.patch.object(smoke.os, "kill") as killed, \
                        mock.patch.object(smoke.os, "killpg") as group_killed:
                    status = smoke.release(work)
                self.assertEqual(status, 1)
                signalled.assert_not_called()
                killed.assert_not_called()
                group_killed.assert_not_called()
                self.assertFalse((work / "hold.json").exists())

    def test_release_does_not_touch_a_live_process_that_is_not_the_app(self) -> None:
        other = self.sentinel()
        start = ps_field(other.pid, "lstart")
        # (record, whether the record must still be there afterwards): the same pid with the same start time is
        # still running, so it may be the app and nothing is cleaned up; another start time means the original is gone.
        cases = {
            "another binary": ({"pid": other.pid, "binary": "/opt/not/Flayer", "start": start}, True),
            "binary that is only a prefix of the command": ({"pid": other.pid, "binary": "/bin/slee", "start": start}, True),
            "binary that is only a path component": ({"pid": other.pid, "binary": "/bin", "start": start}, True),
            "right binary, other start time": ({"pid": other.pid, "binary": "/bin/sleep", "start": "Mon Jan  1 00:00:00 2001"}, False),
            "right binary and start, other recorded command": ({"pid": other.pid, "binary": "/bin/sleep", "start": start,
                                                                "command": "/bin/sleep 61"}, True),
        }
        for name, (record, kept) in cases.items():
            with self.subTest(case=name):
                result, work = self.release(record)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn("nothing was signalled", result.stderr)
                self.assertEqual((work / "hold.json").exists(), kept)
                self.assertIsNone(other.poll(), "an unrelated process was signalled")

    def test_release_accepts_the_matching_process_and_the_shell_form(self) -> None:
        other = self.sentinel()
        record = {"pid": other.pid, "binary": "/bin/sleep", "start": ps_field(other.pid, "lstart"), "command": ps_field(other.pid, "command")}
        result, work = self.release(record)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        other.wait(timeout=15)
        self.assertFalse((work / "hold.json").exists())
        self.assertTrue(self.smoke_module.command_is("/bin/sh /x/Flayer /clip.mkv", "/x/Flayer"))
        self.assertTrue(self.smoke_module.command_is("/x/Flayer /clip.mkv", "/x/Flayer"))
        self.assertFalse(self.smoke_module.command_is("/x/Flayer2 /clip.mkv", "/x/Flayer"))
        self.assertFalse(self.smoke_module.command_is("/bin/sh /y/Flayer /x/Flayer", "/x/Flayer"))
        self.assertFalse(self.smoke_module.command_is("/usr/bin/vi /x/Flayer", "/x/Flayer"))

    # ---- the preference domain --------------------------------------------------------------------

    def test_the_suite_name_follows_the_pinned_derivation(self) -> None:
        folder = "/private/tmp/x y/work-0/ui-root/01 UI隔离数据"
        expected = "flayer.system.tests.ui." + hashlib.sha256(folder.encode("utf-8")).hexdigest()[:24]
        self.assertEqual(self.smoke_module.defaults_suite(Path(folder)), expected)
        self.assertEqual(expected, "flayer.system.tests.ui.985c54c08cc2cc3f44f3366f")  # pinned: computed once with hashlib, written here
        self.assertRegex(expected, self.smoke_module.SUITE_PATTERN.pattern)

    @unittest.skipUnless(SWIFT_SUPPORT.is_file(), "the Swift sources are not part of this tree")
    def test_the_swift_derivation_is_the_one_pinned_here(self) -> None:
        text = SWIFT_SUPPORT.read_text(encoding="utf-8")
        # The derivation is a function of the root now (suiteName(for:)), so the variable is `root`; the hash input is unchanged.
        self.assertIn('static var suiteName: String? { rootURL.map(suiteName(for:)) }', text)
        self.assertIn('SHA256.hash(data: Data(root.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()', text)
        self.assertIn('"flayer.system.tests.ui." + key', text)
        self.assertIn('appendingPathComponent("01 UI隔离数据"', text)

    def test_remove_defaults_suite_refuses_a_name_outside_the_pattern(self) -> None:
        smoke = self.smoke_module
        home = self.root / "home"
        (home / "Library" / "Preferences").mkdir(parents=True)
        bystanders = ["com.apple.finder.plist", "flayer.system.tests.ui.zz.plist", "flayer.system.tests.ui.00000000000000000000000.plist"]
        for name in bystanders:
            (home / "Library" / "Preferences" / name).write_text("x", encoding="utf-8")
        bad = ["com.apple.finder", "../com.apple.finder", "flayer.system.tests.ui.zz", "flayer.system.tests.ui.", "",
               "flayer.system.tests.ui.0000000000000000000000000", "flayer.system.tests.ui.0000000000000000000000000x",
               "flayer.system.tests.ui.0000000000000000000000AB", "prefix.flayer.system.tests.ui.000000000000000000000000",
               "flayer.system.tests.ui.000000000000000000000000/x", "app.flayer.Flayer"]
        with mock.patch.object(smoke.subprocess, "run") as run, mock.patch.object(smoke.pwd, "getpwuid", return_value=mock.Mock(pw_dir=str(home))):
            for name in bad:
                smoke.remove_defaults_suite(name)
            run.assert_not_called()
            good = "flayer.system.tests.ui.0123456789abcdef01234567"
            (home / "Library" / "Preferences" / f"{good}.plist").write_text("x", encoding="utf-8")
            smoke.remove_defaults_suite(good)
            run.assert_called_once_with(["defaults", "delete", good], capture_output=True, check=False)
        self.assertFalse((home / "Library" / "Preferences" / f"{good}.plist").exists())
        self.assertEqual(sorted(path.name for path in (home / "Library" / "Preferences").iterdir()), sorted(bystanders))

    # ---- packaged application: window frames --------------------------------------------------------

    def packaged_app(self, name: str, identifier: str | None, *, before: str, library: str | None = None) -> tuple[Path, Path]:
        """<root>/<name>.app with an Info.plist; the stand-in runs `before` and then reports a playing state."""
        bundle = self.root / f"{name}.app"
        (bundle / "Contents" / "MacOS").mkdir(parents=True)
        info = {"CFBundleName": name}
        if identifier is not None:
            info["CFBundleIdentifier"] = identifier
        (bundle / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
        head = HEALTHY_HEAD.replace("/somewhere/libmpv.2.dylib", library or f"{bundle}/Contents/Frameworks/libmpv.2.dylib")
        binary = self.executable(f"{name}.app/Contents/MacOS/Flayer",
                                 head + 'echo $$ > "$FLAYER_UI_TEST_ROOT/pid"\necho started > "$FLAYER_UI_TEST_ROOT/started"\n' + before + moving_state_script())
        return binary, bundle

    def throwaway_identifier(self) -> str:
        identifier = f"invalid.flayer.smoketest.{secrets.token_hex(6)}"
        self.addCleanup(remove_domain, identifier)
        return identifier

    @staticmethod
    def as_real_user(command: str) -> str:
        """Run a command against the real preferences, as an app that does not honour the scratch home would."""
        return f"env -u CFFIXED_USER_HOME HOME='{REAL_HOME}' {command}\n"

    def seed_frames(self, identifier: str) -> None:
        for key, value in (("NSWindow Frame FlayerMainWindow", "old main"), ("NSWindow Frame FlayerSame", "same"), ("OtherKey", "before")):
            subprocess.run(["defaults", "write", identifier, key, "-string", value], capture_output=True, check=True)

    def frames_script(self, identifier: str) -> str:
        return (self.as_real_user(f"defaults write {identifier} 'NSWindow Frame FlayerMainWindow' -string 'moved by the app'")
                + self.as_real_user(f"defaults write {identifier} 'NSWindow Frame FlayerAdded' -string 'added by the app'")
                + self.as_real_user(f"defaults write {identifier} OtherKey -string 'after'"))

    def assert_frames_restored(self, identifier: str) -> None:
        now = defaults_export(identifier)
        self.assertEqual(now.get("NSWindow Frame FlayerMainWindow"), "old main", now)
        self.assertNotIn("NSWindow Frame FlayerAdded", now)
        self.assertEqual(now.get("NSWindow Frame FlayerSame"), "same")
        self.assertEqual(now.get("OtherKey"), "after", "a key that is not a window frame was touched")

    def test_window_frames_of_a_packaged_app_are_restored(self) -> None:
        identifier = self.throwaway_identifier()
        self.seed_frames(identifier)
        binary, _ = self.packaged_app("Fake", identifier, before=self.frames_script(identifier))
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["window"], "ok")
        self.assert_frames_restored(identifier)
        self.assertNoLeftovers()

    def test_window_frames_are_restored_when_the_window_step_fails(self) -> None:
        identifier = self.throwaway_identifier()
        self.seed_frames(identifier)
        binary, _ = self.packaged_app("Fake", identifier, before=self.frames_script(identifier))
        binary.write_text(binary.read_text(encoding="utf-8").replace('"engine": "mpv"', '"engine": "other"'), encoding="utf-8")
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6", "--gui-seconds", "3")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["window"], "FAIL")
        self.assert_frames_restored(identifier)

    def test_window_frames_for_a_domain_that_did_not_exist_are_removed_again(self) -> None:
        identifier = self.throwaway_identifier()
        self.assertEqual(defaults_export(identifier), {})
        binary, _ = self.packaged_app("Fake", identifier, before=self.as_real_user(f"defaults write {identifier} 'NSWindow Frame Born' -string x"))
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("NSWindow Frame Born", defaults_export(identifier))

    def test_hold_keeps_the_remembered_frames_and_release_restores_them(self) -> None:
        identifier = self.throwaway_identifier()
        self.seed_frames(identifier)
        binary, _ = self.packaged_app("Fake", identifier, before=self.frames_script(identifier))
        result, summary = self.smoke(binary, "--gui", "--hold", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        work = next(self.root.glob("work-*"))
        held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(held["pid"])], capture_output=True, check=False))
        self.assertEqual(held["bundleId"], identifier)
        self.assertEqual(held["windowFrames"], {"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"})
        self.assertEqual(defaults_export(identifier)["NSWindow Frame FlayerMainWindow"], "moved by the app")
        released = subprocess.run([sys.executable, "-I", str(SMOKE), "--release", str(work)], capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
        self.assertFalse(process_alive(held["pid"]))
        self.assert_frames_restored(identifier)

    def test_an_unreadable_bundle_identifier_fails_the_window_step_before_anything_starts(self) -> None:
        binary, _ = self.packaged_app("Fake", None, before="")
        result, summary = self.smoke(binary, "--gui", "--window-timeout", "6")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.statuses(summary)["window"], "FAIL")
        self.assertIn("CFBundleIdentifier", self.details(summary)["window"])
        self.assertEqual(list(self.root.rglob("started")), [])

    # ---- the render step ------------------------------------------------------------------------------

    RENDERER = """\
        if [ "$1" = "--render-ui" ]; then
          out=""; previous=""
          for argument; do [ "$previous" = "--out" ] && out="$argument"; previous="$argument"; done
          echo "$@" > "$RENDER_ARGS"
          mkdir -p "$out"
          picture="${RENDER_PICTURE:-$FAKE_FRAME}"
          cp "$picture" "$out/a--light.png"; cp "$picture" "$out/a--dark.png"; cp "$picture" "$out/b--light.png"
          printf '{"pictures":[{"surface":"a"},{"surface":"a"},{"surface":"b"}%s]}' "$EXTRA_INDEX" > "$out/index.json"
          if [ -n "$PLANT_SUITE" ]; then defaults write "$PLANT_SUITE" probe -int 1; fi
          exit 0
        fi
        """

    def test_render_passes_language_and_size_counts_pictures_and_removes_its_preference_domain(self) -> None:
        work = self.next_work()
        suite = self.smoke_module.defaults_suite(work / "render" / ".render-work" / "01 UI隔离数据")
        self.addCleanup(remove_domain, suite)
        args_file = self.root / "render-args.txt"
        binary = self.executable("Flayer", HEALTHY_HEAD + textwrap.dedent(self.RENDERER) + "exit 1\n")
        result = subprocess.run(self.command(binary, work, "--surface", "a*", "--surface", "b", "--language", "de", "--size", "800x600"),
                                capture_output=True, text=True, timeout=120, check=False,
                                env=self.environment(RENDER_ARGS=str(args_file), EXTRA_INDEX="", PLANT_SUITE=suite))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        arguments = args_file.read_text(encoding="utf-8").split()
        self.assertEqual(arguments[arguments.index("--language") + 1], "de")
        self.assertEqual(arguments[arguments.index("--size") + 1], "800x600")
        self.assertEqual([arguments[index + 1] for index, value in enumerate(arguments) if value == "--surface"], ["a*", "b"])
        self.assertIn("per surface: a 2, b 1", result.stdout)
        self.assertEqual(self.summary_of(work)["renderPictures"], {"a": 2, "b": 1})
        self.assertSuiteGone(suite)

    def test_render_fails_when_the_index_does_not_account_for_the_pictures(self) -> None:
        binary = self.executable("Flayer", HEALTHY_HEAD + textwrap.dedent(self.RENDERER) + "exit 1\n")
        work = self.next_work()
        result = subprocess.run(self.command(binary, work, "--surface", "a"), capture_output=True, text=True, timeout=120, check=False,
                                env=self.environment(RENDER_ARGS=str(self.root / "args.txt"), EXTRA_INDEX=',{"surface":"c"}', PLANT_SUITE=""))
        self.assertEqual(result.returncode, 1)
        self.assertIn("index.json accounts for 4", result.stdout)

    # ---- release: frames that cannot be put back make the exit status 1 ----------------------------

    def held_sentinel(self, identifier: str, frames: dict[str, str]) -> tuple[Path, subprocess.Popen]:
        """A work folder whose hold.json names a live, matching stand-in process and the throw-away domain."""
        other = self.sentinel()
        work = self.next_work()
        work.mkdir(parents=True)
        record = {"pid": other.pid, "binary": "/bin/sleep", "start": ps_field(other.pid, "lstart"), "command": ps_field(other.pid, "command"),
                  "bundleId": identifier, "windowFrames": frames}
        (work / "hold.json").write_text(json.dumps(record), encoding="utf-8")
        return work, other

    def release_in_process(self, work: Path, **patches: object) -> tuple[int, str]:
        smoke = self.smoke_module
        out = io.StringIO()
        with contextlib.ExitStack() as stack:
            for name, value in patches.items():
                stack.enter_context(mock.patch.object(smoke, name, **value))
            stack.enter_context(contextlib.redirect_stdout(out))
            status = smoke.release(work)
        return status, out.getvalue()

    def test_release_returns_1_and_notes_it_when_a_frame_cannot_be_restored(self) -> None:
        identifier = self.throwaway_identifier()
        work, other = self.held_sentinel(identifier, {"NSWindow Frame FlayerMainWindow": "old main"})
        status, out = self.release_in_process(work, restore_frames={"return_value": ["could not rewrite NSWindow Frame FlayerMainWindow"]})
        self.assertEqual(status, 1)
        self.assertIn("not fully restored", out)
        self.assertIn(identifier, out)
        self.assertIn("could not rewrite NSWindow Frame FlayerMainWindow", out)
        other.wait(timeout=15)  # the matching process was still stopped
        self.assertFalse((work / "hold.json").exists())

    def test_release_returns_1_without_raising_when_restoring_frames_raises_step_failure(self) -> None:
        identifier = self.throwaway_identifier()
        work, other = self.held_sentinel(identifier, {"NSWindow Frame FlayerMainWindow": "old main"})
        failure = self.smoke_module.StepFailure("defaults export failed")
        status, out = self.release_in_process(work, restore_frames={"side_effect": failure})
        self.assertEqual(status, 1)
        self.assertIn("not fully restored", out)
        self.assertIn("defaults export failed", out)
        other.wait(timeout=15)
        self.assertFalse((work / "hold.json").exists())

    def test_release_returns_0_when_the_frames_are_restored(self) -> None:
        identifier = self.throwaway_identifier()
        self.seed_frames(identifier)
        wanted = {"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"}
        work, other = self.held_sentinel(identifier, wanted)
        subprocess.run(["defaults", "write", identifier, "NSWindow Frame FlayerMainWindow", "-string", "moved by the app"], capture_output=True, check=True)
        status, out = self.release_in_process(work)
        self.assertEqual(status, 0, out)
        self.assertNotIn("not fully restored", out)
        other.wait(timeout=15)
        self.assert_frames_restored_to(identifier, wanted)
        self.assertFalse((work / "hold.json").exists())

    def assert_frames_restored_to(self, identifier: str, wanted: dict[str, str]) -> None:
        now = defaults_export(identifier)
        for key, value in wanted.items():
            self.assertEqual(now.get(key), value, now)


    # ---- release and ps: the identification must not depend on the caller's environment (round 3, S-a) -------

    def neutral_environment(self, **extra: str) -> dict[str, str]:
        """The caller's environment without any locale variable, then `extra` (to run hold and release under different ones)."""
        environment = {key: value for key, value in self.environment().items() if key != "LANG" and not key.startswith("LC_")}
        environment.update(extra)
        return environment

    def release_under(self, work: Path, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-I", str(SMOKE), "--release", str(work)], capture_output=True, text=True, timeout=90,
                              check=False, env=self.neutral_environment(**extra))

    def test_hold_and_release_under_different_locales_and_time_zones_in_a_folder_with_non_ascii_characters(self) -> None:
        pairs = [({"LC_ALL": "en_US.UTF-8", "TZ": "Asia/Tokyo"}, {"LC_ALL": "C", "TZ": "UTC"}),
                 ({"LC_ALL": "C", "TZ": "America/New_York"}, {"LC_ALL": "de_DE.UTF-8", "TZ": "Asia/Tokyo"}),
                 ({"LC_ALL": "de_DE.UTF-8", "TZ": "UTC"}, {"LC_ALL": "en_US.US-ASCII", "TZ": "Europe/Berlin"})]
        for index, (hold_env, release_env) in enumerate(pairs):
            with self.subTest(hold=hold_env, release=release_env):
                binary = self.executable(f"uni {index} 目录 é/Flayer", HEALTHY_HEAD + moving_state_script())
                work = self.next_work()
                held_run = subprocess.run(self.command(binary, work, "--gui", "--hold", "--window-timeout", "6"), capture_output=True, text=True,
                                          timeout=120, check=False, env=self.neutral_environment(**hold_env))
                self.assertEqual(held_run.returncode, 0, held_run.stdout + held_run.stderr)
                held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
                self.addCleanup(lambda pid=held["pid"]: subprocess.run(["kill", "-9", str(pid)], capture_output=True, check=False))
                self.assertIn("目录 é", held["command"], "the recorded command line is the real text, not an escaped one")
                self.assertTrue(process_alive(held["pid"]))
                released = self.release_under(work, **release_env)
                self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
                self.assertFalse(process_alive(held["pid"]), "the app is still running")
                self.assertFalse((work / "hold.json").exists())

    def test_process_field_gives_the_same_text_whatever_the_callers_locale_and_time_zone(self) -> None:
        binary = self.executable("uni 目录 é/Flayer", "#!/bin/sh\nsleep 60\n")
        process = subprocess.Popen([str(binary)], start_new_session=True)
        self.addCleanup(lambda: (process.kill(), process.wait()))
        time.sleep(0.5)  # the shell has to have replaced its own command line with the script's
        smoke = self.smoke_module
        seen = []
        for variables in ({"LC_ALL": "C", "TZ": "Asia/Tokyo"}, {"LC_ALL": "de_DE.UTF-8", "TZ": "UTC"}, {"LANG": "en_US.UTF-8", "LC_TIME": "ja_JP.UTF-8"}):
            with mock.patch.dict(os.environ, variables):
                seen.append((smoke.process_field(process.pid, "lstart"), smoke.process_field(process.pid, "command")))
        self.assertEqual(len(set(seen)), 1, seen)
        start, command = seen[0]
        self.assertRegex(start, r"^[A-Z][a-z]{2} [A-Z][a-z]{2} \d{1,2} \d\d:\d\d:\d\d \d{4}$")
        self.assertTrue(smoke.command_is(command, str(binary)) or smoke.command_is(command, f"/bin/sh {binary}") or command.startswith(f"/bin/sh {binary}"), command)
        self.assertIn("目录 é", command)

    def test_every_ps_run_gets_a_fixed_locale_and_time_zone(self) -> None:
        smoke = self.smoke_module
        calls = []
        real_run = subprocess.run

        def spy(*args, **kwargs):
            calls.append((args, kwargs))
            return real_run(*args, **kwargs)

        with mock.patch.dict(os.environ, {"LANG": "ja_JP.UTF-8", "LC_TIME": "de_DE.UTF-8", "LC_ALL": "C", "TZ": "Asia/Tokyo", "KEEP_ME": "1"}), \
                mock.patch.object(smoke.subprocess, "run", side_effect=spy):
            smoke.process_field(os.getpid(), "lstart")
        self.assertEqual(len(calls), 1)
        environment = calls[0][1]["env"]
        self.assertEqual((environment["LC_ALL"], environment["TZ"]), ("en_US.UTF-8", "UTC"))
        self.assertNotIn("LANG", environment)
        self.assertNotIn("LC_TIME", environment)
        self.assertEqual(environment.get("KEEP_ME"), "1")

    # ---- release: a refusal about a process that may still be alive cleans up nothing (round 3, S-b) ---------

    def residue(self, identifier: str, **record: object) -> tuple[Path, str]:
        """A work folder with a hold.json, window frames the app has moved since, and a planted preference domain."""
        self.seed_frames(identifier)
        subprocess.run(["defaults", "write", identifier, "NSWindow Frame FlayerMainWindow", "-string", "moved by the app"], capture_output=True, check=True)
        work = self.next_work()
        work.mkdir(parents=True)
        suite = "flayer.system.tests.ui." + secrets.token_hex(12)
        self.plant_suite(suite)
        full = dict(record, bundleId=identifier, suite=suite,
                    windowFrames={"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"})
        (work / "hold.json").write_text(json.dumps(full), encoding="utf-8")
        return work, suite

    def run_release(self, work: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-I", str(SMOKE), "--release", str(work)], capture_output=True, text=True, timeout=60, check=False)

    def assert_nothing_cleaned(self, work: Path, identifier: str, suite: str, before: str) -> None:
        self.assertEqual((work / "hold.json").read_text(encoding="utf-8"), before)
        self.assertEqual(defaults_export(identifier)["NSWindow Frame FlayerMainWindow"], "moved by the app", "the window frames were restored")
        self.assertEqual(defaults_export(suite).get("probe"), 1, "the preference domain was removed")

    def test_a_refused_release_of_a_process_that_may_still_run_cleans_up_nothing_and_can_be_repeated(self) -> None:
        identifier = self.throwaway_identifier()
        other = self.sentinel()
        start = ps_field(other.pid, "lstart")
        for name, record in {"another recorded command": {"binary": "/bin/sleep", "command": "/bin/sleep 61"},
                             "another binary": {"binary": "/opt/not/Flayer"}}.items():
            with self.subTest(case=name):
                work, suite = self.residue(identifier, pid=other.pid, start=start, **record)
                before = (work / "hold.json").read_text(encoding="utf-8")
                for attempt in range(2):  # a second try finds everything where it was
                    result = self.run_release(work)
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(f"pid {other.pid}", result.stderr)
                    self.assertIn("nothing was signalled", result.stderr)
                    self.assertIn("nothing was cleaned up", result.stderr)
                    self.assert_nothing_cleaned(work, identifier, suite, before)
                    self.assertIsNone(other.poll(), "the process was signalled")

    def test_once_the_refused_process_is_gone_the_release_cleans_up(self) -> None:
        identifier = self.throwaway_identifier()
        other = self.sentinel()
        work, suite = self.residue(identifier, pid=other.pid, start=ps_field(other.pid, "lstart"), binary="/opt/not/Flayer")
        before = (work / "hold.json").read_text(encoding="utf-8")
        self.assertEqual(self.run_release(work).returncode, 1)
        self.assert_nothing_cleaned(work, identifier, suite, before)
        other.kill()
        other.wait()
        result = self.run_release(work)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("not running any more", result.stderr)
        self.assertFalse((work / "hold.json").exists())
        self.assert_frames_restored_to(identifier, {"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"})
        self.assertSuiteGone(suite)

    def test_a_release_for_a_pid_that_is_gone_cleans_up_and_exits_1(self) -> None:
        identifier = self.throwaway_identifier()
        other = self.sentinel()
        start = ps_field(other.pid, "lstart")
        other.kill()
        other.wait()
        work, suite = self.residue(identifier, pid=other.pid, start=start, binary="/bin/sleep")
        result = self.run_release(work)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("not running any more", result.stderr)
        self.assertIn("nothing was signalled", result.stderr)
        self.assertFalse((work / "hold.json").exists())
        self.assert_frames_restored_to(identifier, {"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"})
        self.assertSuiteGone(suite)

    def test_a_release_for_a_pid_with_another_start_time_cleans_up_and_leaves_that_process_alone(self) -> None:
        identifier = self.throwaway_identifier()
        other = self.sentinel()
        work, suite = self.residue(identifier, pid=other.pid, start="Mon Jan  1 00:00:00 2001", binary="/bin/sleep")
        result = self.run_release(work)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("another process now", result.stderr)
        self.assertIsNone(other.poll(), "an unrelated process was signalled")
        self.assertFalse((work / "hold.json").exists())
        self.assert_frames_restored_to(identifier, {"NSWindow Frame FlayerMainWindow": "old main", "NSWindow Frame FlayerSame": "same"})
        self.assertSuiteGone(suite)

    # ---- never signal pid 1 or below; signal the group (round 3, S-f) ---------------------------------------------

    def test_only_the_pid_rule_refuses_a_process_that_matches_in_every_other_respect(self) -> None:
        smoke = self.smoke_module
        for pid in (1, 0, -1):
            with self.subTest(pid=pid), tempfile.TemporaryDirectory() as directory:
                work = Path(directory)
                (work / "hold.json").write_text(json.dumps({"pid": pid, "binary": "/x/Flayer", "start": "Mon Jan  1 00:00:00 2001",
                                                            "command": "/x/Flayer clip.mkv"}), encoding="utf-8")
                with mock.patch.object(smoke, "process_field", side_effect=lambda _pid, field: "Mon Jan 1 00:00:00 2001" if field == "lstart" else "/x/Flayer clip.mkv"), \
                        mock.patch.object(smoke, "signal_app") as signalled, mock.patch.object(smoke.os, "kill") as killed, \
                        mock.patch.object(smoke.os, "killpg") as group_killed:
                    status = smoke.release(work)
                self.assertEqual(status, 1)
                signalled.assert_not_called()
                killed.assert_not_called()
                group_killed.assert_not_called()
                with self.assertRaises(ValueError):
                    smoke.validated_hold({"pid": pid, "binary": "/x/Flayer", "start": "x"})

    def test_signal_app_and_quit_never_signal_pid_1_or_below(self) -> None:
        smoke = self.smoke_module
        for pid in (1, 0, -1):
            with self.subTest(pid=pid), mock.patch.object(smoke.os, "kill") as killed, mock.patch.object(smoke.os, "killpg") as group_killed, \
                    mock.patch.object(smoke.os, "getpgid", return_value=pid) as group_of:
                smoke.signal_app(pid, signal.SIGKILL)
                process = mock.Mock(pid=pid)
                process.poll.return_value = None
                smoke.Smoke.quit(process)
                killed.assert_not_called()
                group_killed.assert_not_called()
                group_of.assert_not_called()

    def test_signal_app_signals_the_group_of_a_group_leader_and_the_process_otherwise(self) -> None:
        smoke = self.smoke_module
        with mock.patch.object(smoke.os, "kill") as killed, mock.patch.object(smoke.os, "killpg") as group_killed, \
                mock.patch.object(smoke.os, "getpgid", return_value=4242):
            smoke.signal_app(4242, signal.SIGTERM)
            group_killed.assert_called_once_with(4242, signal.SIGTERM)
            killed.assert_not_called()
        with mock.patch.object(smoke.os, "kill") as killed, mock.patch.object(smoke.os, "killpg") as group_killed, \
                mock.patch.object(smoke.os, "getpgid", return_value=7):
            smoke.signal_app(4242, signal.SIGTERM)
            killed.assert_called_once_with(4242, signal.SIGTERM)
            group_killed.assert_not_called()

    def assert_child_gone(self, work: Path, name: str = "child") -> None:
        pid = (work / "ui-root" / name).read_text(encoding="utf-8").strip()
        self.assertFalse(process_alive(pid), f"the app's child {pid} is still running")

    def remember_child(self, work: Path, name: str = "child") -> None:
        child = work / "ui-root" / name
        if child.exists():
            self.addCleanup(lambda pid=child.read_text(encoding="utf-8").strip(): subprocess.run(["kill", "-9", pid], capture_output=True, check=False))

    def test_release_stops_the_whole_process_group_of_the_app(self) -> None:
        binary = self.window_app(before='sleep 60 &\necho $! > "$FLAYER_UI_TEST_ROOT/child"\n')
        result, _ = self.smoke(binary, "--gui", "--hold", "--window-timeout", "6")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        work = next(self.root.glob("work-*"))
        self.addCleanup(self.remember_child, work)
        held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(held["pid"])], capture_output=True, check=False))
        child = (work / "ui-root" / "child").read_text(encoding="utf-8").strip()
        self.assertTrue(process_alive(child), "the child never ran")
        released = self.run_release(work)
        self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
        self.assertFalse(process_alive(held["pid"]))
        self.assert_child_gone(work)

    def test_the_window_clean_up_kills_a_child_of_the_app_that_ignores_termination(self) -> None:
        # The child ignores SIGTERM (an ignored signal stays ignored across exec), so only the final SIGKILL of the group removes it.
        binary = self.window_app(engine="other", before="( trap '' TERM; exec sleep 60 ) &\necho $! > \"$FLAYER_UI_TEST_ROOT/child\"\n")
        work_before = set(self.root.glob("work-*"))
        self.addCleanup(lambda: [self.remember_child(work) for work in self.root.glob("work-*")])
        self.assert_window_fails(binary, "'other'")
        (work,) = set(self.root.glob("work-*")) - work_before
        self.assertTrue((work / "ui-root" / "child").exists(), "the child never ran")
        self.assert_child_gone(work)

    # ---- signals around the clean-up and after the last step (round 3, S-c) ---------------------------------------

    def in_process(self, smoke_class, *arguments: str, **env: str) -> tuple[int, str, object]:
        """Run Smoke.main() in this process with a subclass that injects a signal by calling on_signal at a chosen point."""
        smoke = self.smoke_module
        saved = {number: signal.getsignal(number) for number in smoke.SIGNALS}
        self.addCleanup(lambda: [signal.signal(number, handler) for number, handler in saved.items()])
        work = self.next_work()
        namespace = smoke.parse(["--ffmpeg", str(self.ffmpeg), "--work", str(work), *arguments])
        instance = smoke_class(namespace)
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.environment(**env)), contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            status = instance.main()
        return status, out.getvalue(), instance

    def test_a_signal_before_the_clean_up_has_begun_still_gets_the_clean_up_done(self) -> None:
        smoke = self.smoke_module
        # The signal lands right before the deferral of the clean-up starts: the case a signal in the first
        # statements of the finally block used to turn into a skipped clean-up (the app, hold.json and the domain left behind).

        class Late(smoke.Smoke):
            armed = False

            def observe(self, process, state_file, launched):
                self.armed = True
                raise smoke.StepFailure("injected failure after the app started")

            def deferred(self):
                if self.armed:
                    self.armed = False
                    self.on_signal(signal.SIGTERM, None)
                return super().deferred()

        binary = self.window_app()
        suite = self.smoke_module.defaults_suite(self.root / "work-0" / "ui-root" / "01 UI隔离数据")
        self.plant_suite(suite)
        status, out, _ = self.in_process(Late, "--binary", str(binary), "--gui", "--window-timeout", "6")
        self.assertEqual(status, 2, out)
        self.assertNoLeftovers()
        self.assertSuiteGone(suite)
        self.assertIn("interrupted by SIGTERM; the app is stopped and the clean-up is done", out)
        self.assertEqual(self.summary_of(self.root / "work-0").get("interrupted"), "SIGTERM")

    def test_a_signal_in_the_middle_of_the_clean_up_does_not_stop_it(self) -> None:
        smoke = self.smoke_module

        class Middle(smoke.Smoke):
            def observe(self, process, state_file, launched):
                raise smoke.StepFailure("injected failure after the app started")

            @staticmethod
            def quit(process):
                process_holder.append(process)
                smoke_instance[0].on_signal(signal.SIGHUP, None)  # lands while the clean-up runs
                smoke.Smoke.quit(process)

        process_holder, smoke_instance = [], []
        binary = self.window_app()
        suite = self.smoke_module.defaults_suite(self.root / "work-0" / "ui-root" / "01 UI隔离数据")
        self.plant_suite(suite)
        original_init = Middle.__init__
        Middle.__init__ = lambda this, args: (original_init(this, args), smoke_instance.append(this))[0]
        status, out, _ = self.in_process(Middle, "--binary", str(binary), "--gui", "--window-timeout", "6")
        self.assertEqual(status, 2, out)
        self.assertEqual(len(process_holder), 1)
        self.assertNoLeftovers()
        self.assertSuiteGone(suite)
        self.assertIn("interrupted by SIGHUP; the app is stopped and the clean-up is done", out)

    def test_a_clean_up_that_failed_is_not_reported_as_done(self) -> None:
        smoke = self.smoke_module

        class Broken(smoke.Smoke):
            def observe(self, process, state_file, launched):
                self.on_signal(signal.SIGTERM, None)
                raise AssertionError("not reached")

            @staticmethod
            def quit(process):
                smoke.Smoke.quit(process)
                raise OSError("injected: could not stop the app")

        status, out, _ = self.in_process(Broken, "--binary", str(self.window_app()), "--gui", "--window-timeout", "6")
        self.assertEqual(status, 2, out)
        self.assertIn("note: could not quit the app", out)
        self.assertIn("the clean-up is not complete", out)
        self.assertNotIn("the clean-up is done", out)
        for pid_file in self.root.rglob("pid"):  # quit() did run before it failed
            self.assertFalse(process_alive(pid_file.read_text(encoding="utf-8").strip()))

    def test_an_interruption_after_hold_names_the_app_that_was_left_running(self) -> None:
        smoke = self.smoke_module

        class AfterHold(smoke.Smoke):
            fired = False

            def deferred(self):
                if self.left_running is not None and not self.fired:  # the app has been kept: the next deferral is the clean-up's
                    self.fired = True
                    self.on_signal(signal.SIGTERM, None)  # right before the clean-up of the window step begins
                return super().deferred()

        binary = self.window_app()
        status, out, instance = self.in_process(AfterHold, "--binary", str(binary), "--gui", "--hold", "--window-timeout", "6")
        work = instance.work
        held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(held["pid"])], capture_output=True, check=False))
        self.assertEqual(status, 2, out)
        self.assertTrue(process_alive(held["pid"]), "--hold must leave the app running")
        self.assertIn(f"left running on purpose by --hold as pid {held['pid']}", out)
        self.assertIn(f"--release {work}", out)
        self.assertNotIn("the app is stopped", out)
        self.assertEqual(self.summary_of(work).get("leftRunningPid"), held["pid"])
        # The app is a child of this test process (it was started in-process), so reap it as soon as release has stopped it.
        releasing = subprocess.Popen([sys.executable, "-I", str(SMOKE), "--release", str(work)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        os.waitpid(held["pid"], 0)
        out_release, err_release = releasing.communicate(timeout=60)
        self.assertEqual(releasing.returncode, 0, out_release + err_release)
        self.assertFalse(process_alive(held["pid"]))

    def test_an_interruption_before_any_window_says_that_no_window_was_opened(self) -> None:
        smoke = self.smoke_module

        class Early(smoke.Smoke):
            def version(self):
                self.on_signal(signal.SIGINT, None)
                return "unreachable"

        status, out, instance = self.in_process(Early, "--binary", str(self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")))
        self.assertEqual(status, 2, out)
        self.assertIn("interrupted by SIGINT; no window had been opened and the clean-up is done", out)
        self.assertNotIn("the app is stopped", out)

    def test_a_signal_while_the_summary_is_written_or_after_the_last_step_is_not_a_traceback(self) -> None:
        smoke = self.smoke_module
        binary = self.executable("Flayer", HEALTHY_HEAD + "exit 1\n")

        class DuringSummary(smoke.Smoke):
            def write_summary(self):
                self.on_signal(signal.SIGTERM, None)
                super().write_summary()

        class AfterLastStep(smoke.Smoke):
            def run_steps(self):
                super().run_steps()
                self.on_signal(signal.SIGHUP, None)

        for name, cls, expected in (("summary", DuringSummary, None), ("after the steps", AfterLastStep, "SIGHUP")):
            with self.subTest(where=name):
                status, out, instance = self.in_process(cls, "--binary", str(binary))
                self.assertEqual(status, 2, out)
                self.assertTrue((instance.work / "summary.json").is_file())
                self.assertEqual(self.summary_of(instance.work).get("interrupted"), expected)
                self.assertIn("5 passed", out)

    # ---- the preference domain name follows what the Swift side hashes (round 3, S-d) -------------------------------

    # Computed by compiling the expression of FlayerUITestSupport.swift (URL(fileURLWithPath:).standardizedFileURL, appendingPathComponent,
    # .path, SHA256, first 12 bytes) as a stand-alone command-line program and running it on each root; the folder below is "<root>/01 UI隔离数据".
    SWIFT_VECTORS = {
        "/private/tmp/r3 a/ui-root": "9b9baa150f819c5090354732",
        "/private/tmp/work 目录/ui-root": "4c3e7e9470eb03f3510f77c7",
        "/private/tmp/caf\u00e9 \u304c\u304e/ui-root": "a12b577ea195eae4cf1f8d67",  # accented Latin and voiced kana, composed
        "/private/tmp/cafe\u0301 \u304b\u3099\u304d\u3099/ui-root": "a12b577ea195eae4cf1f8d67",  # the same, decomposed: the same name
        "/private/tmp/\ud55c\uae00/ui-root": "f02954e91d330451b87270b7",  # Hangul syllables
        "/private/tmp/\u2126 \u212b/ui-root": "6ec90fe83a391a70d824ba7e",  # OHM and ANGSTROM SIGN: a plain NFD would change them, the Swift side does not
    }

    def test_the_suite_name_equals_what_the_swift_expression_gives(self) -> None:
        for root, key in self.SWIFT_VECTORS.items():
            with self.subTest(root=ascii(root)):
                self.assertEqual(self.smoke_module.defaults_suite(Path(root) / "01 UI隔离数据"), "flayer.system.tests.ui." + key)

    def test_the_suite_candidates_cover_the_other_spellings_and_only_those(self) -> None:
        smoke = self.smoke_module
        plain = smoke.defaults_suite_names(Path("/private/tmp/r3 a/ui-root/01 UI隔离数据"))
        self.assertEqual(plain, ["flayer.system.tests.ui.9b9baa150f819c5090354732"])
        composed = smoke.defaults_suite_names(Path("/private/tmp/caf\u00e9/ui-root/01 UI隔离数据"))
        self.assertEqual(composed[0], smoke.defaults_suite(Path("/private/tmp/caf\u00e9/ui-root/01 UI隔离数据")))
        self.assertEqual(len(composed), 2, "the path as given is the second candidate")
        ohm = smoke.defaults_suite_names(Path("/private/tmp/\u2126 \u212b/ui-root/01 UI隔离数据"))
        self.assertEqual(ohm[0], "flayer.system.tests.ui.6ec90fe83a391a70d824ba7e")
        self.assertEqual(len(ohm), 2)
        for name in composed + ohm:
            self.assertRegex(name, smoke.SUITE_PATTERN.pattern)

    def test_remove_defaults_suites_removes_every_candidate_and_nothing_else(self) -> None:
        smoke = self.smoke_module
        names = smoke.defaults_suite_names(Path("/private/tmp/\u2126 \u212b r3/ui-root/01 UI隔离数据"))
        self.assertEqual(len(names), 2)
        for name in names:
            self.plant_suite(name)
        bystander = "flayer.system.tests.ui." + secrets.token_hex(12)
        self.plant_suite(bystander)
        smoke.remove_defaults_suites(names)
        for name in names:
            self.assertSuiteGone(name)
        self.assertEqual(defaults_export(bystander).get("probe"), 1)

    def test_a_run_in_a_folder_with_accented_and_kana_names_removes_the_domain_the_app_would_have_made(self) -> None:
        # The domain is spelled out here from the decomposed text (what the app hashes), independently of the code under test.
        folder = self.root / "caf\u00e9 \u304c\u304e"
        folder.mkdir()
        work = folder / "w"
        decomposed = f"{work}/ui-root/01 UI隔离数据".replace("caf\u00e9 \u304c\u304e", "cafe\u0301 \u304b\u3099\u304d\u3099")
        suite = "flayer.system.tests.ui." + hashlib.sha256(decomposed.encode("utf-8")).digest()[:12].hex()
        self.plant_suite(suite)
        result = subprocess.run(self.command(self.window_app(), work, "--gui", "--window-timeout", "6"), capture_output=True, text=True,
                                timeout=120, check=False, env=self.environment())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertSuiteGone(suite)

    # ---- the render step looks at every picture (round 3, S-e) --------------------------------------------------------

    def render_with(self, picture: Path | None, renderer: str | None = None) -> tuple[subprocess.CompletedProcess[str], dict]:
        binary = self.executable("Flayer", HEALTHY_HEAD + textwrap.dedent(renderer or self.RENDERER) + "exit 1\n")
        work = self.next_work()
        env = self.environment(RENDER_ARGS=str(self.root / "args.txt"), EXTRA_INDEX="", PLANT_SUITE="")
        if picture is not None:
            env["RENDER_PICTURE"] = str(picture)
        result = subprocess.run(self.command(binary, work, "--surface", "a"), capture_output=True, text=True, timeout=120, check=False, env=env)
        return result, self.summary_of(work)

    def test_render_fails_when_the_pictures_are_not_pictures(self) -> None:
        good = png(640, 360)
        cases = {
            "an empty file": (b"", "is empty"),
            "text": (b"this is not a picture, just text that is long enough to have a header", "has no PNG signature"),
            "only the signature": (b"\x89PNG\r\n\x1a\n", "has no IHDR header"),
            "a wrong header chunk": (good[:12] + b"IDAT" + good[16:], "has no IHDR header"),
            "a width of zero": (png(0, 360), "is 0x360"),
            "a height of zero": (png(640, 0), "is 640x0"),
        }
        for name, (content, reason) in cases.items():
            with self.subTest(case=name):
                broken = self.root / f"broken-{len(list(self.root.glob('broken-*')))}.png"
                broken.write_bytes(content)
                result, summary = self.render_with(broken)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(self.statuses(summary)["render"], "FAIL")
                detail = self.details(summary)["render"]
                self.assertIn("3 of 3 pictures are not usable PNG files", detail)
                self.assertIn(f"a--dark.png {reason}", detail)

    def test_render_passes_when_every_picture_is_a_png_and_names_only_the_bad_ones_when_some_are_not(self) -> None:
        result, summary = self.render_with(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.statuses(summary)["render"], "ok")
        renderer = """\
            if [ "$1" = "--render-ui" ]; then
              out=""; previous=""
              for argument; do [ "$previous" = "--out" ] && out="$argument"; previous="$argument"; done
              mkdir -p "$out"
              cp "$FAKE_FRAME" "$out/a--light.png"; : > "$out/a--dark.png"; cp "$FAKE_FRAME" "$out/b--light.png"
              printf '{"pictures":[{"surface":"a"},{"surface":"a"},{"surface":"b"}]}' > "$out/index.json"
              exit 0
            fi
            """
        result, summary = self.render_with(None, renderer)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        detail = self.details(summary)["render"]
        self.assertIn("1 of 3 pictures are not usable PNG files: a--dark.png is empty", detail)
        self.assertNotIn("a--light.png", detail)
        self.assertNotIn("b--light.png", detail)

    def test_render_names_only_the_first_few_offenders(self) -> None:
        renderer = """\
            if [ "$1" = "--render-ui" ]; then
              out=""; previous=""
              for argument; do [ "$previous" = "--out" ] && out="$argument"; previous="$argument"; done
              mkdir -p "$out"
              entries=""
              for number in 1 2 3 4 5 6 7 8; do
                : > "$out/p$number.png"
                entries="$entries{\\"surface\\":\\"s\\"},"
              done
              printf '{"pictures":[%s{"surface":"s"}]}' "$entries" > "$out/index.json"
              exit 0
            fi
            """
        result, summary = self.render_with(None, renderer)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        detail = self.details(summary)["render"]
        self.assertIn("8 of 8 pictures are not usable PNG files", detail)
        for number in range(1, 6):
            self.assertIn(f"p{number}.png is empty", detail)
        self.assertNotIn("p6.png", detail)
        self.assertIn("and 3 more", detail)


    # ---- round 4: a signal at any instruction of the window step, and a run that ends in any other way -------------

    @staticmethod
    def stop_and_reap(process: subprocess.Popen) -> None:
        """Kill a stand-in this test process started itself and collect it (a Popen that is dropped while running warns)."""
        process.kill()
        process.wait()

    def interrupted_run(self, smoke_class, *arguments: str):
        """Run main() in this process with a stand-in app and a planted preference domain; returns what happened."""
        smoke = self.smoke_module
        work = self.next_work()
        suite = self.suite_of(work)
        self.plant_suite(suite)
        original = smoke.remove_defaults_suites
        attempts: list[list[str]] = []

        def spy(names):
            attempts.append(list(names))
            return original(names)

        with mock.patch.object(smoke, "remove_defaults_suites", side_effect=spy):
            status, out, instance = self.in_process(smoke_class, "--binary", str(self.window_app()), "--gui", "--window-timeout", "6", *arguments)
        self.assertEqual(instance.work, work)
        return status, out, instance, suite, attempts

    def assert_the_interruption_was_handled_truthfully(self, status, out, instance, suite, attempts) -> None:
        """Exit status 2; the stand-in gone, hold.json absent, the domain removal attempted and done, and the message true
        (or, when --hold had already decided to keep the app: the app alive, hold.json there, and the message saying so)."""
        self.assertEqual(status, 2, out)
        run = instance.window_run
        self.assertIsNotNone(run, out)
        summary = self.summary_of(instance.work)
        self.assertEqual(summary.get("interrupted"), "SIGTERM", out)
        alive = run.process.poll() is None
        facts = summary["windowFacts"]
        self.assertEqual((facts["appRunning"], facts["holdFile"]), (alive, (instance.work / "hold.json").exists()), facts)
        if run.keep:
            self.addCleanup(self.stop_and_reap, run.process)
            self.assertTrue(alive, "--hold had kept the app, so it must be running")
            self.assertTrue((instance.work / "hold.json").exists())
            self.assertIn(f"left running on purpose by --hold as pid {run.process.pid}", out)
            self.assertNotIn("the app is stopped", out)
            self.assertEqual(summary.get("leftRunningPid"), run.process.pid)
            return
        self.assertFalse(alive, f"the app is still running after the interruption:\n{out}")
        with self.assertRaises(ProcessLookupError):
            os.killpg(run.process.pid, 0)  # nothing of its process group is left either
        self.assertFalse((instance.work / "hold.json").exists(), "hold.json was left behind")
        self.assertNotIn("leftRunningPid", summary)
        self.assertIn([suite], [names[:1] for names in attempts], f"the preference domain removal was never attempted: {attempts}")
        self.assertSuiteGone(suite)
        self.assertIn("interrupted by SIGTERM; the app is stopped and the clean-up is done", out)
        self.assertNotIn("STILL RUNNING", out)
        self.assertEqual(facts["cleanupDone"], True)

    def test_a_signal_in_the_gap_before_protected_has_entered_its_try_still_stops_the_app(self) -> None:
        # The reviewer's reproduction: the attribute load of self.protected, the first thing in window()'s finally block, raises.
        smoke = self.smoke_module

        class Gap(smoke.Smoke):
            armed = False

            def observe(self, process, state_file, launched):
                self.armed = True
                raise smoke.StepFailure("injected failure after the app started")

            @property
            def protected(self):
                if self.armed:
                    self.armed = False
                    self.on_signal(signal.SIGTERM, None)  # the handler raises Interrupted here
                return super().protected

            def clean_window(self, run):
                masks.append(signal.pthread_sigmask(signal.SIG_BLOCK, []))  # what is blocked while the clean-up runs
                return super().clean_window(run)

        masks: list = []
        outcome = self.interrupted_run(Gap)
        self.assert_the_interruption_was_handled_truthfully(*outcome)
        self.assertEqual(len(masks), 1, "the clean-up must have been run once, by main(), not by window()")
        for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            self.assertIn(number, masks[0], f"{number.name} was not blocked during the clean-up")

    def test_a_signal_at_the_instant_the_app_has_been_started_still_stops_it(self) -> None:
        # The signal arrives exactly when Popen returns, before window() has stored the process anywhere. Starting the app
        # is deferred, so the signal is only remembered there and raised after the process is on record; without the
        # deferral the process would be lost and the app left running with nobody knowing its pid.
        smoke = self.smoke_module
        holder: list = []
        started: list = []
        real_popen = subprocess.Popen

        class AtStart(smoke.Smoke):
            def __init__(self, arguments):
                super().__init__(arguments)
                holder.append(self)

        def popen(*arguments, **options):
            process = real_popen(*arguments, **options)
            if options.get("start_new_session") and "FLAYER_UI_TEST_ROOT" in (options.get("env") or {}):
                started.append(process)
                self.addCleanup(self.stop_and_reap, process)  # if the script loses it, this test must not leave it behind
                holder[0].on_signal(signal.SIGTERM, None)
            return process

        with mock.patch.object(smoke.subprocess, "Popen", side_effect=popen):
            outcome = self.interrupted_run(AtStart)
        self.assertEqual(len(started), 1, "the stand-in app was not started exactly once")
        self.assertIsNotNone(outcome[2].window_run.process, "the started process was never put on record")
        self.assertIs(outcome[2].window_run.process, started[0])
        self.assert_the_interruption_was_handled_truthfully(*outcome)

    def test_a_signal_before_the_body_of_the_window_step_ends_still_stops_the_app(self) -> None:
        # Right after observe() has succeeded in the --hold branch: the app is running, hold.json holds only the first record,
        # and --hold has not decided to keep the app yet.
        smoke = self.smoke_module
        seen = {"calls": 0}

        class BeforeKeep(smoke.Smoke):
            def observe(self, process, state_file, launched):
                return "stand-in observed"

        real_process_field = smoke.process_field

        def process_field(pid, field):
            seen["calls"] += 1
            if seen["calls"] == 2:  # the first call of the --hold branch: runs inside the body, before `keep` is set
                instance_holder[0].on_signal(signal.SIGTERM, None)
            return real_process_field(pid, field)

        instance_holder: list = []
        init = BeforeKeep.__init__
        BeforeKeep.__init__ = lambda this, args: (init(this, args), instance_holder.append(this))[0]
        with mock.patch.object(smoke, "process_field", side_effect=process_field):
            outcome = self.interrupted_run(BeforeKeep, "--hold")
        self.assertEqual(seen["calls"], 2)
        self.assertFalse(outcome[2].window_run.keep, "the injection came too late: --hold had already kept the app")
        self.assert_the_interruption_was_handled_truthfully(*outcome)

    def executed_offsets_of_window(self, smoke_class, *arguments: str) -> list[int]:
        """Byte offsets of the instructions of Smoke.window that run after observe() has returned or raised, in a run that ends the given way."""
        smoke = self.smoke_module
        code = smoke.Smoke.window.__code__
        reached: list[int] = []

        def local(frame, event, argument):
            frame.f_trace_opcodes = True  # only takes effect when set from the local trace function
            if event == "opcode" and frame.f_locals["self"].observed and frame.f_lasti not in reached:
                reached.append(frame.f_lasti)
            return local

        def trace(frame, event, argument):
            if frame.f_code is code:
                frame.f_trace_opcodes = True
                return local
            return None

        sys.settrace(trace)
        try:
            self.interrupted_run_unchecked(smoke_class, *arguments)
        finally:
            sys.settrace(None)
        return reached

    def interrupted_run_unchecked(self, smoke_class, *arguments: str):
        status, out, instance = self.in_process(smoke_class, "--binary", str(self.window_app()), "--gui", "--window-timeout", "6", *arguments)
        if instance.window_run.keep:
            self.stop_and_reap(instance.window_run.process)
        (instance.work / "hold.json").unlink(missing_ok=True)

    def test_a_signal_at_every_instruction_after_observe_still_leaves_nothing_running(self) -> None:
        smoke = self.smoke_module
        code = smoke.Smoke.window.__code__
        positions = {instruction.offset: instruction.positions.lineno for instruction in dis.get_instructions(code)}
        lines, first = inspect.getsourcelines(smoke.Smoke.window)

        class Ends(smoke.Smoke):
            observed = False  # set when observe() has returned or raised: from then on the app is running and nothing is waiting

            def observe(self, process, state_file, launched):
                self.observed = True
                if self.hold_scenario == "fail":
                    raise smoke.StepFailure("injected failure after the app started")
                return "stand-in observed"

            hold_scenario = "pass"

        class Fails(Ends):
            hold_scenario = "fail"

        scenarios = (("the step passes", Ends, ()), ("the step fails", Fails, ()), ("--hold keeps the app", Ends, ("--hold",)))
        swept = 0
        for label, smoke_class, arguments in scenarios:
            offsets = self.executed_offsets_of_window(smoke_class, *arguments)
            self.assertGreater(len(offsets), 5, f"the trace saw no instructions of window() after observe(): {label}")
            for offset in offsets:
                line_text = lines[positions[offset] - first].strip() if positions.get(offset) else "(compiler-generated, no line)"
                with self.subTest(scenario=label, offset=offset, line=line_text):
                    state = {"fired": False}

                    def local(frame, event, argument, offset=offset, state=state):
                        frame.f_trace_opcodes = True
                        if event == "opcode" and frame.f_lasti == offset and not state["fired"]:
                            state["fired"] = True
                            frame.f_locals["self"].on_signal(signal.SIGTERM, None)  # raises Interrupted into window()
                        return local

                    def trace(frame, event, argument, local=local):
                        if frame.f_code is code:
                            frame.f_trace_opcodes = True
                            return local
                        return None

                    sys.settrace(trace)
                    try:
                        outcome = self.interrupted_run(smoke_class, *arguments)
                    finally:
                        sys.settrace(None)
                    self.assertTrue(state["fired"], "the signal was never injected")
                    self.assert_the_interruption_was_handled_truthfully(*outcome)
                    swept += 1
        self.assertGreater(swept, 20)

    def test_the_renderers_domain_is_removed_when_a_signal_lands_in_the_gap_of_the_render_step(self) -> None:
        smoke = self.smoke_module

        class RenderGap(smoke.Smoke):
            armed = True

            @property
            def protected(self):
                if self.armed:
                    self.armed = False
                    self.on_signal(signal.SIGHUP, None)
                return super().protected

        work = self.next_work()
        suite = self.smoke_module.defaults_suite(work / "render" / ".render-work" / "01 UI隔离数据")
        self.addCleanup(remove_domain, suite)
        binary = self.executable("Flayer", HEALTHY_HEAD + textwrap.dedent(self.RENDERER) + "exit 1\n")
        status, out, instance = self.in_process(RenderGap, "--binary", str(binary), "--surface", "a",
                                                RENDER_ARGS=str(self.root / "args.txt"), EXTRA_INDEX="", PLANT_SUITE=suite)
        self.assertEqual(status, 2, out)
        self.assertSuiteGone(suite)
        self.assertIn("interrupted by SIGHUP; no window had been opened and the clean-up is done", out)

    def test_the_message_does_not_claim_a_stopped_app_or_a_finished_clean_up_that_is_not_true(self) -> None:
        # The facts are looked at when the message is written: a process that is still there is named, whatever path led here.
        smoke = self.smoke_module
        process = subprocess.Popen(["/bin/sleep", "60"], start_new_session=True)
        self.addCleanup(lambda: (process.kill(), process.wait()))
        instance = smoke.Smoke(smoke.parse(["--ffmpeg", str(self.ffmpeg), "--work", str(self.next_work())]))
        instance.interrupted = signal.SIGTERM
        run = smoke.WindowRun(["flayer.system.tests.ui." + "0" * 24], self.root / "hold.json", None, {})
        run.process = process
        instance.window_run = run
        running = instance.interruption_message()
        self.assertIn(f"STILL RUNNING as pid {process.pid}", running)
        self.assertIn("the clean-up did not run to its end", running)
        self.assertNotIn("the app is stopped", running)
        self.assertNotIn("the clean-up is done", running)
        run.done = True
        (self.root / "hold.json").write_text("{}", encoding="utf-8")
        self.assertIn("is still there", instance.interruption_message())
        process.kill()
        process.wait()
        stopped = instance.interruption_message()
        self.assertIn("the app is stopped and the clean-up is done", stopped)

    def test_an_exception_that_no_step_caught_still_gives_a_summary_the_clean_up_and_a_failing_status(self) -> None:
        smoke = self.smoke_module

        class Boom(BaseException):
            """Not an Exception, so step() lets it through."""

        class InStep(smoke.Smoke):
            def observe(self, process, state_file, launched):
                raise Boom("injected inside the window step")

        class AfterSteps(smoke.Smoke):
            def run_steps(self):
                super().run_steps()
                raise RuntimeError("injected after the last step")

        for name, smoke_class, expected in (("inside the window step", InStep, "Boom: injected inside the window step"),
                                            ("after the last step", AfterSteps, "RuntimeError: injected after the last step")):
            with self.subTest(where=name):
                work = self.next_work()
                suite = self.suite_of(work)
                self.plant_suite(suite)
                status, out, instance = self.in_process(smoke_class, "--binary", str(self.window_app()), "--gui", "--window-timeout", "6")
                self.assertEqual(status, 1, out)
                summary = self.summary_of(work)
                self.assertEqual(summary.get("crashed"), expected, out)
                self.assertNotIn("interrupted", summary)
                self.assertEqual(summary["windowFacts"]["appRunning"], False)
                self.assertNoLeftovers()
                self.assertSuiteGone(suite)

    def test_a_crash_after_hold_names_the_app_that_is_still_running(self) -> None:
        smoke = self.smoke_module

        class AfterHold(smoke.Smoke):
            def run_steps(self):
                super().run_steps()
                raise RuntimeError("injected after the last step")

        status, out, instance = self.in_process(AfterHold, "--binary", str(self.window_app()), "--gui", "--hold", "--window-timeout", "6")
        pid = instance.window_run.process.pid
        self.addCleanup(self.stop_and_reap, instance.window_run.process)
        self.assertEqual(status, 1, out)
        summary = self.summary_of(instance.work)
        self.assertEqual((summary["crashed"], summary.get("leftRunningPid")), ("RuntimeError: injected after the last step", pid))
        self.assertTrue(process_alive(pid))
        self.assertTrue((instance.work / "hold.json").exists(), "--release needs it")

    # ---- a closed standard output (round 4, S-4) ---------------------------------------------------------------------

    def run_with_a_reader_that_leaves(self, binary: Path, gate: Path, *extra: str, wait_for: Path | None = None) -> tuple[int, str, Path]:
        """Run smoke with standard output piped into a reader that reads the first line and then closes the pipe, exactly the
        reviewer's reproduction; the stand-in waits for the gate file, which is created only after the pipe is closed."""
        work = self.next_work()
        process = subprocess.Popen(self.command(binary, work, *extra), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   env=self.environment(GATE=str(gate)))
        self.addCleanup(lambda: process.kill() if process.poll() is None else None)
        first = process.stdout.readline()
        self.assertTrue(first.startswith("smoke:"), first)
        if wait_for is not None:
            deadline = time.monotonic() + 30
            while not (work / wait_for).exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue((work / wait_for).exists(), "the stand-in never started")
        process.stdout.close()
        gate.write_text("go", encoding="utf-8")
        error = process.stderr.read()
        return process.wait(timeout=120), error, work

    GATED_HEAD = ("#!/bin/sh\nn=0; while [ ! -e \"$GATE\" ] && [ \"$n\" -lt 150 ]; do n=$((n+1)); sleep 0.1; done\n"
                  + HEALTHY_HEAD.split("\n", 1)[1])

    def test_a_reader_that_closes_standard_output_still_leaves_a_summary_and_a_failing_status(self) -> None:
        binary = self.executable("Flayer", self.GATED_HEAD + "exit 1\n")
        status, error, work = self.run_with_a_reader_that_leaves(binary, self.root / "gate")
        self.assertEqual(status, 1, error)  # not 120, which Python gives when the last flush fails
        self.assertNotIn("Traceback", error)
        self.assertIn("unexpected BrokenPipeError", error)
        summary = self.summary_of(work)
        self.assertTrue(summary, "no summary.json was written")
        self.assertTrue(summary["crashed"].startswith("BrokenPipeError"), summary)
        self.assertEqual(len(summary["steps"]), 1, "the first step finished and its line could not be printed")

    def test_a_reader_that_closes_standard_output_during_the_window_step_still_cleans_up(self) -> None:
        gate = self.root / "gate"
        binary = self.executable("Flayer", HEALTHY_HEAD + 'echo $$ > "$FLAYER_UI_TEST_ROOT/pid"\n'
                                 'n=0; while [ ! -e "$GATE" ] && [ "$n" -lt 150 ]; do n=$((n+1)); sleep 0.1; done\n' + moving_state_script())
        work = self.next_work()
        suite = self.suite_of(work)
        self.plant_suite(suite)
        status, error, _ = self.run_with_a_reader_that_leaves(binary, gate, "--gui", "--window-timeout", "10", wait_for=Path("ui-root") / "pid")
        self.assertEqual(status, 1, error)
        self.assertNotIn("Traceback", error)
        summary = self.summary_of(work)
        self.assertTrue(summary["crashed"].startswith("BrokenPipeError"), summary)
        self.assertEqual(summary["windowFacts"]["appRunning"], False)
        self.assertNoLeftovers()
        self.assertSuiteGone(suite)

    # ---- a binary path with runs of white space (round 4, S-5) -----------------------------------------------------

    def test_hold_and_release_work_for_a_binary_whose_path_has_a_double_space_or_a_tab(self) -> None:
        for name in ("dbl  space", "tab\there", "mix \t of  both"):
            with self.subTest(folder=repr(name)):
                binary = self.executable(f"{name}/Flayer", HEALTHY_HEAD + moving_state_script())
                work = self.next_work()
                held_run = subprocess.run(self.command(binary, work, "--gui", "--hold", "--window-timeout", "6"), capture_output=True, text=True,
                                          timeout=120, check=False, env=self.environment())
                self.assertEqual(held_run.returncode, 0, held_run.stdout + held_run.stderr)
                held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
                self.addCleanup(lambda pid=held["pid"]: subprocess.run(["kill", "-9", str(pid)], capture_output=True, check=False))
                self.assertTrue(process_alive(held["pid"]))
                released = self.run_release(work)
                self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
                self.assertNotIn("nothing was signalled", released.stderr)
                self.assertFalse(process_alive(held["pid"]), "the app is still running")
                self.assertFalse((work / "hold.json").exists())

    def test_command_is_compares_with_the_binary_in_the_spelling_ps_uses_and_still_refuses_what_it_refused(self) -> None:
        smoke = self.smoke_module
        command_is = smoke.command_is
        self.assertTrue(command_is("/x/a b/Flayer /clip.mkv", "/x/a  b/Flayer"))
        self.assertTrue(command_is("/x/a\\011b/Flayer /clip.mkv", "/x/a\tb/Flayer"))  # ps prints a tab as its octal escape
        self.assertTrue(command_is("/bin/sh /x/a b/Flayer /clip.mkv", "/x/a  b/Flayer"))
        self.assertTrue(command_is("/x/a^Ab/Flayer /clip.mkv", "/x/a\x01b/Flayer"))
        self.assertFalse(command_is("/x/a b/Flayer2 /clip.mkv", "/x/a  b/Flayer"))   # only a prefix
        self.assertFalse(command_is("/x/a b/Flayer /clip.mkv", "/x/a  b"))          # only a path component
        self.assertFalse(command_is("/y/a b/Flayer /clip.mkv", "/x/a  b/Flayer"))   # another binary
        self.assertFalse(command_is("/bin/sh /y/Flayer /x/a b/Flayer", "/x/a  b/Flayer"))
        self.assertFalse(command_is("/x/a\\011b/Flayer /clip.mkv", "/x/a b/Flayer"))  # a tab is not a space for ps
        # The spelling follows what the real `ps` prints: a stand-in started from a folder with such characters.
        for name in ("one  two", "tab\there", "ctl\x01x", "del\x7fx"):
            with self.subTest(folder=repr(name)):
                binary = self.executable(f"{name}/Flayer", "#!/bin/sh\nsleep 60\n")
                process = subprocess.Popen([str(binary)], start_new_session=True)
                self.addCleanup(lambda p=process: (p.kill(), p.wait()))
                command = None
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and not (command and smoke.command_is(command, str(binary))):
                    command = smoke.process_field(process.pid, "command")  # until the shell shows the script's command line
                self.assertTrue(command and smoke.command_is(command, str(binary)), command)

    # ---- release uses the alternatives recorded in hold.json (round 4, S-3) ---------------------------------------------

    def test_release_removes_the_alternative_domains_recorded_in_hold_json(self) -> None:
        # A work folder whose name has a composed accent: the app hashes the decomposed spelling, the script also records the
        # spelling as given. Both names are spelled out here from the text, independently of the code under test.
        folder = self.root / "café"
        folder.mkdir()
        work = folder / "w"
        data = f"{work}/ui-root/01 UI隔离数据"
        primary = "flayer.system.tests.ui." + hashlib.sha256(data.replace("café", "café").encode("utf-8")).digest()[:12].hex()
        alternative = "flayer.system.tests.ui." + hashlib.sha256(data.encode("utf-8")).digest()[:12].hex()
        self.assertNotEqual(primary, alternative)
        held_run = subprocess.run(self.command(self.window_app(), work, "--gui", "--hold", "--window-timeout", "6"), capture_output=True, text=True,
                                  timeout=120, check=False, env=self.environment())
        self.assertEqual(held_run.returncode, 0, held_run.stdout + held_run.stderr)
        held = json.loads((work / "hold.json").read_text(encoding="utf-8"))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(held["pid"])], capture_output=True, check=False))
        self.assertEqual((held["suite"], held["suiteAlternatives"]), (primary, [alternative]), "hold.json must record every spelling")
        self.plant_suite(primary)
        self.plant_suite(alternative)
        released = self.run_release(work)
        self.assertEqual(released.returncode, 0, released.stdout + released.stderr)
        self.assertSuiteGone(primary)
        self.assertSuiteGone(alternative)  # only a release that reads suiteAlternatives from the record removes this one


if __name__ == "__main__":
    unittest.main()
