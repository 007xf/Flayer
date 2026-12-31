#!/usr/bin/env python3
"""Smoke test of a built Flayer: launch it, play a clip, read the state back.

Run from anywhere (the default binary and work directory are found from this file's own location):

    python3 -I .claude/skills/verify/smoke.py [--binary .build/debug/Flayer] [--gui]
                                              [--surface GLOB]... [--language CODE] [--size WxH]
                                              [--work NEW_DIR]

Headless steps (always): version, a generated clip without an audio track, `backend capabilities`,
`backend inspect` with a decoded frame and an external subtitle, and one deliberate failure.
`--surface` renders interface pictures for a person or an agent to look at (`--language` and `--size`
are passed on to the renderer and only make sense together with it).
`--gui` opens the real window on an isolated data root, with the volume preset to zero and a clip that
has no audio track, waits until playback advances, and quits it again.
`--gui --seed pages [--page NAME]` opens the window on the app's sample content instead of the clip (no file argument) and waits
for the requested page (home by default) with nothing playing.
`--gui --hold` leaves that window running so that it can be driven by hand or by an agent; the state
file keeps updating. `--release WORK_DIR` quits it and cleans up.

Nothing here reads or writes the user's own Flayer data: every child process gets a scratch home, and
the window step uses FLAYER_UI_TEST_ROOT. What the scratch home cannot cover is cleaned up by name:
the one preference domain `flayer.system.tests.ui.<hash>` the isolated start (and the renderer) creates,
and, for a packaged app, the `NSWindow Frame ...` keys AppKit keeps under the bundle identifier; they
are put back as they were. The script prints one line per step and writes summary.json into the work
directory, whatever happens: a termination signal, an exception that no step caught, even a standard
output that has been closed (the exit status is then 1 and summary.json names the exception under
"crashed"; the window clean-up has still run).

Signals: SIGTERM, SIGHUP and SIGINT end the run cleanly: the app is stopped (except one that --hold
left running on purpose, which the message names), the clean-up is done, the summary is written and the
exit status is 2. A signal that lands while the clean-up starts, or after the last step, is remembered
and acted on once the clean-up is finished; it never ends the script with a traceback. What the
interruption message and summary.json ("windowFacts") say about the app is observed when they are
written (is the process this run started still there, does hold.json exist, did the clean-up reach
its end), not inferred from the code path taken: the message says "the app is stopped" only when the
process is seen to be gone, and otherwise names the pid that is still running.

`--release WORK_DIR` identifies the process from hold.json (pid, start time, command line) and signals
it only when all three still match. `ps` is always run with a fixed locale (en_US.UTF-8) and time zone
(UTC), so hold and release agree whatever LC_*, LANG and TZ each of them runs under and whatever
characters the binary's path has; the recorded and the live command line are compared as `ps` spells them, and the binary
path is put into that spelling first (so a path with two spaces or a tab in it can be released). When the pid is gone, or has another start time (it is another
process now), the original is no longer running and everything is cleaned up (window frames,
preference domain, hold.json) with exit status 1. When the same pid with the same start time still
runs but its command line is not the recorded one, the app may still be alive: nothing is signalled,
nothing is cleaned up (hold.json, window frames and preference domain stay), the script prints what it
found and the pid, and the exit status is 1; stop the process by hand, then run --release again.

The render step checks every picture: a PNG signature, an IHDR header and a width and height that are
not zero (the first few offenders are named). It still does not judge what the pictures look like.

Exit status: 0 every requested step passed (skipped steps are listed), 1 a step failed (or the script
itself failed unexpectedly, or --release could not stop what it was asked to, or refused because the
recorded process did not match), 2 the
script could not do what was asked (missing binary, missing ffmpeg, work directory not new, --gui
without a graphical session, a signal, wrong options, nothing to release).
"""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
import plistlib
import pwd
import re
import shutil
import signal
import struct
import subprocess
import sys
import time
import unicodedata
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
VERSION_PATTERN = re.compile(r"^Flayer \d+\.\d+\.\d+ \(build \d+\)$")
SUITE_PATTERN = re.compile(r"flayer\.system\.tests\.ui\.[0-9a-f]{24}")
BUNDLE_ID_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,200}")
FRAME_KEY_PREFIX = "NSWindow Frame "
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# `ps` text is compared between two runs of this script, so it is produced under one fixed environment: a
# UTF-8 locale (any other makes it print non-ASCII bytes as M-xx escapes, even into a pipe) and UTC.
PS_LOCALE = "en_US.UTF-8"
PS_TIME_ZONE = "UTC"
# Apple's file-system form of a path (what URL.path hands to the Swift side) is a canonical decomposition
# that leaves these ranges alone (TN1150); checked against the Swift side for every decomposable code point.
UNDECOMPOSED_RANGES = ((0x2000, 0x2FFF), (0xF900, 0xFAFF), (0x2F800, 0x2FAFF))
CLIP_SIZE = (640, 360)
SIGNALS = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
SEED_CLIP_NAME = "seed-clip.mkv"  # FlayerUITestPageSeed.clipName
SEED_CLIP_SECONDS = 600  # long enough to drag the progress bar and to hold the sample resume positions
SEED_PAGES = ("home", "recents", "cinema", "vod", "drives", "settings", "detail")
SUBTITLE_TEXT = """1
00:00:01,000 --> 00:00:02,500
First cue

2
00:00:03,000 --> 00:00:04,500
Second cue

3
00:00:05,000 --> 00:00:06,500
Third cue
"""


class StepFailure(Exception):
    pass


class Interrupted(BaseException):
    """A termination signal arrived. Not an Exception on purpose: no step may swallow it."""

    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum

    @property
    def name(self) -> str:
        return signal.Signals(self.signum).name


def squeeze(text: str) -> str:
    """Runs of white space (spaces, tabs, newlines) collapsed to one space, ends trimmed. `ps` prints a command line
    this way, so `ps` text and everything compared with it go through here (process_field, ps_spelling, release)."""
    return " ".join(text.split())


def ps_spelling(path: str) -> str:
    """How `ps` shows a path inside a command line, so that a path can be compared with `ps` text like with like. Measured on
    macOS: a tab or a newline is printed as its octal escape (\\011, \\012), another control character as ^ and a letter (^A,
    ^M, ^?), everything else as it is; then runs of white space collapse (squeeze). What this gives up: two paths that
    differ only in runs of white space, or one that contains the text \\011 where the other has a tab, compare equal; the pid
    and the start time must still match as well, so only the very process that was recorded can be accepted. Characters
    that `ps` spells in a way not covered here (C1 controls, bytes that are not UTF-8) make a binary that cannot be
    released: nothing is signalled and nothing is cleaned up, as for any other mismatch."""
    spelled = []
    for character in path:
        code = ord(character)
        if character in "\t\n":
            spelled.append(f"\\{code:03o}")
        elif code < 0x20:
            spelled.append("^" + chr(code + 0x40))
        elif code == 0x7F:
            spelled.append("^?")
        else:
            spelled.append(character)
    return squeeze("".join(spelled))


def one_line(text: object, limit: int = 300) -> str:
    return squeeze(str(text))[:limit]


def emit(text: str, *, error: bool = False) -> None:
    """Print for the places that must go on whatever the output is doing (clean-up notes, the end of the run): a closed
    or full output is not allowed to stop a clean-up or the writing of summary.json."""
    try:
        print(text, file=sys.stderr if error else sys.stdout, flush=True)
    except (OSError, ValueError):
        pass


class WindowRun:
    """What the window step has started and what it still owes. It lives on the Smoke object from the moment something
    needs cleaning up, so that the clean-up can be completed from outside window() whenever window() was left before
    its own clean-up finished (see Smoke.settle)."""

    def __init__(self, suites: list[str], hold_file: Path, bundle_id: str | None, frames_before: dict[str, object]) -> None:
        self.suites = suites
        self.hold_file = hold_file
        self.bundle_id = bundle_id
        self.frames_before = frames_before
        self.log = None
        self.process: subprocess.Popen | None = None
        self.keep = False  # --hold: the app is left running on purpose
        self.finished: set[str] = set()  # clean-up actions that have succeeded; they are not repeated
        self.done = False  # the clean-up function ran to its end


class Smoke:
    def __init__(self, args: argparse.Namespace) -> None:
        self.binary = Path(args.binary).resolve() if args.binary else (REPO_ROOT / ".build" / "debug" / "Flayer")
        self.work = Path(args.work).resolve() if args.work else self.default_work()
        self.surfaces: list[str] = args.surface or []
        self.language: str | None = args.language
        self.size: str | None = args.size
        self.gui = args.gui
        self.seed: str | None = args.seed
        self.page: str = args.page or "home"
        self.hold = args.hold
        self.gui_seconds = args.gui_seconds
        self.window_timeout = args.window_timeout
        self.clip_seconds = args.clip_seconds if args.clip_seconds is not None else SEED_CLIP_SECONDS if args.seed else 8
        self.ffmpeg = args.ffmpeg
        self.results: list[dict[str, object]] = []
        self.home = self.work / "home"
        self.clip = self.work / "media" / "clip.mkv"
        self.subtitle = self.work / "media" / "clip.srt"
        self.mpv_log = self.work / "mpv.log"
        self.state_file = self.work / "state.json"
        self.render_pictures: dict[str, int] = {}
        self.window_ran = False
        self.unable: str | None = None
        self.interrupted: int | None = None
        self.deferring = False
        self.pending: int | None = None
        self.raising = False
        self.left_running: int | None = None  # pid of an app --hold left running on purpose
        self.cleanup_problems = 0
        self.window_run: WindowRun | None = None
        self.render_suites: list[str] = []
        self.render_cleaned = True
        self.crashed: str | None = None

    @staticmethod
    def default_work() -> Path:
        stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
        return (REPO_ROOT / ".build" / "verify" / f"{stamp}-{os.getpid()}").resolve()

    # ---- signals --------------------------------------------------------------------------------

    def on_signal(self, signum: int, _frame: object) -> None:
        if self.raising:  # one interruption is being handled; a second signal must not break its clean-up
            return
        if self.deferring:
            if self.pending is None:
                self.pending = signum
            return
        self.raising = True
        raise Interrupted(signum)

    @contextlib.contextmanager
    def deferred(self):
        """Signals arriving inside are remembered, not raised: for starting the app and for the clean-up,
        where an exception at the wrong moment would lose the process or skip a removal."""
        previous = self.deferring
        self.deferring = True
        try:
            yield
        finally:
            self.deferring = previous

    def protected(self, action) -> None:
        """Run a clean-up with signals deferred. A signal that lands before the deferral has begun (the very
        first instructions) raises Interrupted out of the `with`; it is remembered, the clean-up still runs,
        and check_pending() raises it afterwards. The action must be safe to run twice."""
        while True:
            try:
                with self.deferred():
                    action()
                return
            except Interrupted as interruption:
                if self.pending is None:
                    self.pending = interruption.signum

    def check_pending(self) -> None:
        if self.pending is not None and not self.deferring:
            signum, self.pending = self.pending, None
            self.raising = True
            raise Interrupted(signum)

    # ---- plumbing -------------------------------------------------------------------------------

    def environment(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = {key: value for key, value in os.environ.items() if not key.startswith("FLAYER_")}
        env["HOME"] = str(self.home)
        env["CFFIXED_USER_HOME"] = str(self.home)
        if extra:
            env.update(extra)
        return env

    def run(self, arguments: list[str], timeout: float, extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        try:
            return subprocess.run([str(self.binary), *arguments], env=self.environment(extra), capture_output=True,
                                  text=True, timeout=timeout, check=False)
        except subprocess.TimeoutExpired as error:
            raise StepFailure(f"no exit within {timeout:.0f} s: {' '.join(arguments[:3])}") from error

    def step(self, name: str, body) -> None:
        started = time.monotonic()
        raised: Interrupted | None = None
        try:
            detail = body()
            status = "ok"
        except StepFailure as failure:
            detail, status = one_line(failure, 600), "FAIL"
        except Interrupted as interruption:
            detail, status, raised = f"interrupted by {interruption.name}", "FAIL", interruption
        except Exception as error:  # noqa: BLE001 - any surprise is a failed step, never a traceback without a summary
            detail, status = f"{type(error).__name__}: {one_line(error, 400)}", "FAIL"
        if isinstance(detail, tuple):
            status, detail = detail
        elapsed = time.monotonic() - started
        self.results.append({"step": name, "status": status, "detail": detail, "seconds": round(elapsed, 2)})
        print(f"{status:<5}{name:<14}{detail}  ({elapsed:.1f} s)", flush=True)
        if raised is not None:
            raise raised

    @staticmethod
    def json_of(text: str, what: str) -> dict:
        try:
            value = json.loads(text)
        except json.JSONDecodeError as error:
            raise StepFailure(f"{what} is not JSON: {text.strip()[:200]!r}") from error
        if not isinstance(value, dict):
            raise StepFailure(f"{what} is not a JSON object")
        return value

    # ---- steps ----------------------------------------------------------------------------------

    def version(self) -> str:
        result = self.run(["--version"], 30)
        line = result.stdout.strip()
        if result.returncode != 0 or not VERSION_PATTERN.match(line):
            raise StepFailure(f"exit {result.returncode}, printed {line[:120]!r}")
        return line

    def media(self) -> str:
        self.clip.parent.mkdir(parents=True)
        self.subtitle.write_text(SUBTITLE_TEXT, encoding="utf-8")
        width, height = CLIP_SIZE
        command = [self.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                   f"testsrc2=s={width}x{height}:r=30:d={self.clip_seconds}", "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                   "-g", "30", str(self.clip)]
        try:
            made = subprocess.run(command, capture_output=True, text=True, timeout=120, check=False)
        except subprocess.TimeoutExpired as error:
            raise StepFailure("ffmpeg did not finish within 120 s") from error
        if made.returncode != 0 or not self.clip.is_file():
            raise StepFailure(f"ffmpeg exit {made.returncode}: {made.stderr.strip()[-200:]}")
        return f"{self.clip.name}, {width}x{height}, {self.clip_seconds} s, video only"

    def capabilities(self) -> str:
        result = self.run(["backend", "capabilities"], 120)
        if result.returncode != 0:
            raise StepFailure(f"exit {result.returncode}: {result.stderr.strip()[:200]}")
        report = self.json_of(result.stdout, "capabilities output")
        native = report.get("nativeBackend") or {}
        if native.get("available") is not True:
            raise StepFailure(f"libmpv did not load: {native.get('reason', 'no reason given')}")
        library = str(native.get("library", ""))
        bundle = next((parent for parent in self.binary.parents if parent.suffix == ".app"), None)
        if bundle is not None and not library.startswith(str(bundle) + "/"):
            raise StepFailure(f"a packaged app loaded libmpv from outside its bundle: {library}")
        count = (report.get("resources") or {}).get("commandCatalogCount", 0)
        if not isinstance(count, int) or isinstance(count, bool) or count <= 0:
            raise StepFailure("the command catalogue is empty")
        (self.work / "capabilities.json").write_text(result.stdout, encoding="utf-8")
        return f"libmpv {library}; {count} catalogue commands"

    def inspect(self) -> str:
        frame = self.work / "frame.png"
        result = self.run(["backend", "inspect", "--input", str(self.clip), "--subtitle", str(self.subtitle), "--at", "2",
                           "--width", str(CLIP_SIZE[0]), "--height", str(CLIP_SIZE[1]), "--frame", str(frame)], 120)
        if result.returncode != 0:
            raise StepFailure(f"exit {result.returncode}: {result.stderr.strip()[:200]}")
        report = self.json_of(result.stdout, "inspect output")
        (self.work / "inspect.json").write_text(result.stdout, encoding="utf-8")
        problems = []
        video = report.get("video") or {}
        if (video.get("width"), video.get("height")) != CLIP_SIZE:
            problems.append(f"video size {video.get('width')}x{video.get('height')}")
        duration = report.get("duration")
        if not isinstance(duration, (int, float)) or abs(duration - self.clip_seconds) > 0.5:
            problems.append(f"duration {duration}")
        position = report.get("position")
        if not isinstance(position, (int, float)) or abs(position - 2) > 0.5:
            problems.append(f"position {position} after seeking to 2")
        kinds = [str(track.get("kind")) for track in report.get("tracks") or []]
        if "video" not in kinds:
            problems.append("no video track")
        if any(kind == "audio" for kind in kinds):
            problems.append("the clip has an audio track; it must be silent by construction")
        if not any(track.get("external") for track in report.get("tracks") or [] if str(track.get("kind")).startswith("sub")):
            problems.append("the external subtitle was not loaded")
        if report.get("renderedFrame") is not True:
            problems.append("no frame was rendered")
        elif not frame.is_file():
            problems.append("no frame file was written")
        else:
            size = png_size(frame)
            if size != CLIP_SIZE:
                problems.append(f"the frame is {size[0]}x{size[1]}, expected {CLIP_SIZE[0]}x{CLIP_SIZE[1]}")
            elif distinct_bytes(frame) < 32:
                problems.append("the decoded frame is blank")
        if problems:
            raise StepFailure("; ".join(problems))
        return f"{len(kinds)} tracks ({', '.join(kinds)}), frame {frame.stat().st_size} bytes, renderer {report.get('renderer')}"

    def refusal(self) -> str:
        missing = self.work / "media" / "not-there.mkv"
        result = self.run(["backend", "inspect", "--input", str(missing)], 60)
        if result.returncode != 1:
            raise StepFailure(f"a missing file gave exit {result.returncode}, expected 1")
        report = None
        for line in reversed(result.stderr.splitlines()):
            try:
                value = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(value, dict):
                report = value
                break
        if report is None:
            raise StepFailure(f"no JSON error object on stderr: {result.stderr.strip()[:200]!r}")
        if report.get("ok") is not False or not report.get("category"):
            raise StepFailure(f"unexpected error shape: {one_line(report, 200)}")
        return f"missing file refused with category {report['category']}"

    def render(self) -> str:
        output = self.work / "render"
        # The renderer sets FLAYER_UI_TEST_ROOT to <out>/.render-work itself; its fixtures create the
        # preferences domain derived from the data folder in there (FlayerRenderUI.swift).
        suites = defaults_suite_names(output / ".render-work" / "01 UI隔离数据")
        self.render_suites, self.render_cleaned = suites, False  # from here on the domain is owed a removal (see settle)
        arguments = ["--render-ui", "--out", str(output), "--appearance", "both"]
        for pattern in self.surfaces:
            arguments += ["--surface", pattern]
        if self.language:
            arguments += ["--language", self.language]
        if self.size:
            arguments += ["--size", self.size]
        try:
            result = self.run(arguments, 600)
            if result.returncode != 0:
                raise StepFailure(f"exit {result.returncode}: {(result.stderr or result.stdout).strip()[:300]}")
            pictures = sorted(output.rglob("*.png"))
            if not pictures:
                raise StepFailure("no picture was written")
            offenders = [f"{picture.relative_to(output)} {problem}" for picture in pictures if (problem := picture_problem(picture))]
            if offenders:
                more = f", and {len(offenders) - 5} more" if len(offenders) > 5 else ""
                raise StepFailure(f"{len(offenders)} of {len(pictures)} pictures are not usable PNG files: {'; '.join(offenders[:5])}{more}")
            counts = count_pictures(output)
            self.render_pictures = counts
            totals = ", ".join(f"{name} {count}" for name, count in sorted(counts.items()))
            counted = sum(counts.values())
            if counted != len(pictures):
                raise StepFailure(f"{len(pictures)} picture files but index.json accounts for {counted} ({totals})")
            return (f"{len(pictures)} pictures for {len(counts)} surfaces in {output} (look at them; this step only proves they were drawn)"
                    f"\n      per surface: {totals}")
        finally:
            self.protected(self.clean_render)
            self.check_pending()

    def clean_render(self) -> None:
        remove_defaults_suites(self.render_suites)
        self.render_cleaned = True

    def window(self):
        try:
            manager = subprocess.run(["launchctl", "managername"], capture_output=True, text=True, check=False).stdout.strip()
        except OSError:
            manager = ""
        if manager != "Aqua":
            self.unable = (f"--gui needs a graphical session and this one is {manager or 'unknown'}: run without --gui, and say in the "
                           f"commit stamp that the window step was not run")
            return ("skip", f"no graphical session (launchctl managername: {manager or 'unknown'})")
        contents = self.binary.read_bytes()
        if b"FLAYER_UI_TEST_ROOT" not in contents:
            raise StepFailure("this build has no isolated start; opening it would use the real library")
        if self.seed and b"FLAYER_UI_TEST_SEED" not in contents:
            raise StepFailure("this build cannot fill the window with sample content")
        # A packaged app keeps window frames in the user's real preferences under its bundle identifier.
        bundle = next((parent for parent in self.binary.parents if parent.suffix == ".app"), None)
        bundle_id: str | None = None
        frames_before: dict[str, object] = {}
        if bundle is not None:
            bundle_id = bundle_identifier(bundle)
            frames_before = read_frames(bundle_id)
        root = self.work / "ui-root"
        data = root / "01 UI隔离数据"
        data.mkdir(parents=True, mode=0o700)
        (data / "01 设置.json").write_text('{"lastVolume":0,"rememberVolume":true}', encoding="utf-8")
        suites = defaults_suite_names(data)
        arguments, extra = [str(self.clip)], {}
        if self.seed:
            shutil.copyfile(self.clip, root / SEED_CLIP_NAME)
            arguments, extra = [], {"FLAYER_UI_TEST_SEED": self.seed, "FLAYER_UI_TEST_PAGE": self.page}
        hold_file = self.work / "hold.json"
        self.window_ran = True
        # Everything the clean-up needs lives in `run`, on self, from here on. window() itself cleans up in its finally
        # block, but a signal can land in the few bytecodes before that block's protected() has entered its own try; the
        # exception then leaves window() with the app running. main() completes the clean-up in that case (settle),
        # from `run`, so no point in this function matters for it.
        run = self.window_run = WindowRun(suites, hold_file, bundle_id, frames_before)
        try:
            run.log = (self.work / "window.log").open("w", encoding="utf-8")
            launched = time.time()
            with self.deferred():  # the process is stored in `run` before any signal can be raised
                run.process = subprocess.Popen([str(self.binary), *arguments], stdout=run.log, stderr=subprocess.STDOUT, start_new_session=True,
                                               env=self.environment({"FLAYER_UI_TEST_ROOT": str(root), "FLAYER_UI_STATE_FILE": str(self.state_file),
                                                                     "FLAYER_MPV_LOG_FILE": str(self.mpv_log), **extra}))
            process = run.process
            self.check_pending()
            record = {"pid": process.pid, "binary": str(self.binary), "start": process_field(process.pid, "lstart"), "command": None,
                      "suite": suites[0], "suiteAlternatives": suites[1:], "state": str(self.state_file), "bundleId": bundle_id, "windowFrames": frames_before}
            hold_file.write_text(json.dumps(record, ensure_ascii=False) + "\n", encoding="utf-8")
            detail = self.observe(process, self.state_file, launched)
            if self.hold:
                record["start"] = process_field(process.pid, "lstart")
                record["command"] = process_field(process.pid, "command")
                if not record["start"] or not record["command"]:
                    raise StepFailure("the app is not running any more; its start time could not be recorded for --release")
                with self.deferred():  # the record, the decision to keep the app and the note of it go together
                    hold_file.write_text(json.dumps(record, ensure_ascii=False) + "\n", encoding="utf-8")
                    run.keep = True
                    self.left_running = process.pid
                return f"{detail}; left running as pid {process.pid}, state file {self.state_file}"
            return detail
        finally:
            self.protected(lambda: self.clean_window(run))
            self.check_pending()

    def clean_window(self, run: WindowRun) -> None:
        """Everything the window step owes, each action once (it is safe to call again after an interruption: what has
        succeeded is not repeated). `run.done` is the last statement: it says the function ran to its end."""
        if run.done:
            return
        if run.log is not None:
            self.guarded("close the log", run.log.close)
        if not run.keep:
            if run.process is not None and "quit" not in run.finished:
                if self.guarded("quit the app", lambda: self.quit(run.process)):
                    run.finished.add("quit")
            if run.bundle_id is not None and "frames" not in run.finished:
                if self.guarded("restore the window frames", lambda: self.restore_and_report(run.bundle_id, run.frames_before)):
                    run.finished.add("frames")
            if "suites" not in run.finished:
                if self.guarded("remove the preference domain", lambda: remove_defaults_suites(run.suites)):
                    run.finished.add("suites")
            if "hold" not in run.finished:
                if self.guarded("remove hold.json", lambda: run.hold_file.unlink(missing_ok=True)):
                    run.finished.add("hold")
        run.done = True

    def settle(self) -> None:
        """Complete whatever clean-up is still owed, whatever way the steps were left (a signal at any instruction, an
        exception nobody caught). Called from main() with `deferring` already set, so the handler only remembers a signal;
        the mask makes that true at the operating-system level as well, so nothing can be raised or lost while it runs.
        A signal that arrives meanwhile is delivered when the mask is lifted and found in `pending`.

        Why no interleaving leaves the app running: window() stores the process in `self.window_run` inside a deferred
        block, and every way out of window() (return, StepFailure, Interrupted, any other exception) ends in main(),
        which calls this after it has set `deferring`. The one Interrupted a run can raise (`raising` is set when it is
        raised and later signals are only remembered) is raised either inside main()'s try, where it is caught, or not
        at all; main() sets `deferring` as the last statement of that try, so a signal after it cannot be raised either.
        What remains is the time before the deferral and the masks are set, during which the clean-up has not started;
        it is covered because the Interrupted is caught by main(), which then runs this. Whatever this finds not done
        is done now; the message that follows says what is observed afterwards, not what should be."""
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
        try:
            run = self.window_run
            if run is not None and not run.done:
                try:
                    self.clean_window(run)
                except Exception as error:  # noqa: BLE001 - the facts below then show what is still there
                    self.cleanup_problems += 1
                    emit(f"note: the window clean-up failed: {type(error).__name__}: {one_line(error)}")
            if not self.render_cleaned:
                self.guarded("remove the preference domain of the renderer", self.clean_render)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)

    def guarded(self, what: str, action) -> bool:
        """Run one clean-up action; a failure is noted and counted, never raised. True when it succeeded."""
        try:
            action()
        except Exception as error:  # noqa: BLE001 - one failed clean-up action must not skip the others
            self.cleanup_problems += 1
            emit(f"note: could not {what}: {type(error).__name__}: {one_line(error)}")
            return False
        return True

    def restore_and_report(self, bundle_id: str, frames_before: dict[str, object]) -> None:
        problems = restore_frames(bundle_id, frames_before)
        if problems:
            self.cleanup_problems += 1
            emit(f"note: window frame preferences of {bundle_id} not fully restored: {'; '.join(problems)}")

    def opengl_errors(self) -> list[str]:
        """The OpenGL errors in the mpv log of the window step; empty when the app wrote no log."""
        try:
            text = self.mpv_log.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return []
        return [one_line(line, 200) for line in text.splitlines() if "[e]" in line and "OpenGL error" in line]

    def observe(self, process: subprocess.Popen, state_file: Path, launched: float) -> str:
        def read() -> dict | None:
            try:
                value = json.loads(state_file.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                return None
            return value if isinstance(value, dict) else None

        def wait_for(condition, seconds: float, what: str) -> dict:
            deadline = time.monotonic() + seconds
            last = None
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise StepFailure(f"the app exited with status {process.returncode} while waiting for {what}")
                last = read()
                if last is not None and last.get("isolatedDataRoot") is not True:
                    raise StepFailure("the app is not running on the isolated data root")
                if last is not None and last.get("playbackPhase") == "failed":
                    raise StepFailure("playback failed (see the error card; window.log has the process output)")
                if last is not None and condition(last):
                    return last
                time.sleep(0.2)
            seen = {key: last.get(key) for key in ("playbackPhase", "hasMedia", "position", "mainWindowVisible")} if last else None
            raise StepFailure(f"{what} did not happen within {seconds:.0f} s; last state {seen}")

        first = wait_for(lambda s: s.get("mainWindowVisible") is True, self.window_timeout, "the main window")
        if self.seed:
            return self.observe_seeded(wait_for, first, launched)
        playing = wait_for(lambda s: s.get("playbackPhase") == "playing" and s.get("hasMedia") is True, self.window_timeout, "playback")
        later = wait_for(lambda s: s.get("position", 0) >= playing.get("position", 0) + 1.0, self.gui_seconds + 5,
                         "the position advancing by one second")
        engine = later.get("engine")
        if engine != "mpv":
            raise StepFailure(f"the playback engine is {engine!r}, expected 'mpv' (the generated MKV always goes to the mpv line)")
        frames = later.get("nativeRenderedFrames")
        if isinstance(frames, bool) or not isinstance(frames, (int, float)) or frames <= 0:
            raise StepFailure(f"mpv is playing but no frame reached the window (nativeRenderedFrames {frames!r})")
        problems = self.opengl_errors()
        if problems:
            # A draw without a usable framebuffer still counts as a frame: the position advances over a black picture.
            raise StepFailure(f"mpv reported {len(problems)} OpenGL errors, the picture may be black: {problems[0]}")
        if later.get("playlistCount") != 1:
            raise StepFailure(f"the queue holds {later.get('playlistCount')} items, expected 1")
        window_at = first.get("firstWindowTimestampUnix")
        cold = f"{window_at - launched:.1f} s to the window" if isinstance(window_at, (int, float)) else "window time unknown"
        return (f"engine {engine}, position {playing.get('position'):.1f} -> {later.get('position'):.1f} s, "
                f"{frames} frames, {cold}")

    def observe_seeded(self, wait_for, first: dict, launched: float) -> str:
        """The seeded window passes when it shows the requested page over the sample library with nothing playing."""
        if first.get("seededPages") is not True:
            raise StepFailure("the app did not report that it filled the window with sample content")
        route = "home" if self.page in ("settings", "detail") else self.page

        def arrived(state: dict) -> bool:
            count = state.get("libraryTitleCount")
            return (state.get("homePage") == route and isinstance(count, int) and count > 0 and state.get("hasMedia") is False
                    and state.get("playbackPhase") == "idle" and state.get("titlePageOpen") is (self.page == "detail")
                    and (self.page != "settings" or state.get("settingsVisible") is True))

        state = wait_for(arrived, self.window_timeout, f"the sample page {self.page!r}")
        window_at = first.get("firstWindowTimestampUnix")
        cold = f"{window_at - launched:.1f} s to the window" if isinstance(window_at, (int, float)) else "window time unknown"
        number = state.get("settingsWindowNumber" if self.page == "settings" else "mainWindowNumber")
        return (f"sample page {self.page}, {state.get('libraryTitleCount')} titles, window number {number}, {cold}")

    @staticmethod
    def quit(process: subprocess.Popen) -> None:
        """Stop the app and anything it started (it leads its own session, so its group is its own)."""
        group = process.pid if process.pid > 1 else None
        if process.poll() is None:
            signal_app(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                signal_app(process.pid, signal.SIGKILL)
                process.wait(timeout=10)
                emit("note: the app ignored SIGTERM for 10 s and was killed")
        # Leftover members of the group (the leader is reaped, so the group id cannot belong to anything else).
        if group is not None:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(group, signal.SIGKILL)

    # ---- driver ---------------------------------------------------------------------------------

    def main(self) -> int:
        if not self.binary.is_file() or not os.access(self.binary, os.X_OK):
            print(f"smoke: no executable at {self.binary}; build first", file=sys.stderr)
            return 2
        if shutil.which(self.ffmpeg) is None:
            print(f"smoke: {self.ffmpeg} not found; it is needed to make the clip", file=sys.stderr)
            return 2
        if self.work.exists() and not self.work.is_dir():
            print(f"smoke: --work {self.work} exists and is not a directory; give a new one", file=sys.stderr)
            return 2
        if self.work.exists() and any(self.work.iterdir()):
            print(f"smoke: work directory {self.work} is not empty; give a new one", file=sys.stderr)
            return 2
        try:
            self.home.mkdir(parents=True)
        except OSError as error:
            print(f"smoke: cannot create the work directory {self.work}: {error}", file=sys.stderr)
            return 2
        # The handlers are installed inside the try that catches what they raise, so there is no instruction at which a
        # signal can raise Interrupted outside it (before they are installed a signal ends the script the default way;
        # nothing has been started then). The body of the outer try ends with `self.deferring = True`: a signal before
        # that statement raises Interrupted inside a try that catches it; after it the handler only remembers. The
        # handlers below cannot be interrupted either: the one Interrupted a run can raise has been raised by then
        # (`raising`), or none has and `deferring` is set.
        try:
            try:
                for signum in SIGNALS:
                    signal.signal(signum, self.on_signal)
                print(f"smoke: {self.binary}\nwork:  {self.work}", flush=True)
                self.run_steps()
                self.check_pending()
            except Interrupted as interruption:
                self.interrupted = interruption.signum
            except BaseException as error:  # noqa: BLE001 - whatever escaped the steps: record it, clean up, write the summary
                self.crashed = f"{type(error).__name__}: {one_line(error, 400)}"
            self.deferring = True  # from here on a signal is remembered, never raised: the summary and the status must come out
        except Interrupted as interruption:  # landed between the end of the steps and the line above
            self.interrupted = self.interrupted or interruption.signum
            self.deferring = True
        self.settle()  # the window clean-up and the renderer's domain, if window() or render() was left before they finished
        if self.interrupted is None and self.pending is not None:
            self.interrupted = self.pending
        if self.interrupted is not None:
            emit(self.interruption_message(self.window_facts()))
        if self.crashed is not None:
            facts = self.window_facts()
            if facts is not None and facts["appRunning"]:
                app = (f"the app is left running as pid {facts['pid']} (--release {self.work} stops it)" if facts["keptOnPurpose"]
                       else f"the app is STILL RUNNING as pid {facts['pid']} (stop it yourself: kill {facts['pid']})")
            else:
                app = "no app is running"
            emit(f"smoke: stopped by an unexpected {self.crashed}; {app}; see summary.json", error=True)
        self.write_summary()

        failed = [result for result in self.results if result["status"] == "FAIL"]
        skipped = [result for result in self.results if result["status"] == "skip"]
        passed = [result for result in self.results if result["status"] == "ok"]
        not_run = [] if self.gui else ["window (no --gui)"]
        tail = f"; not run: {', '.join(not_run)}" if not_run else ""
        emit(f"smoke: {len(passed)} passed, {len(failed)} failed, {len(skipped)} skipped{tail}")
        if self.interrupted is None and self.pending is not None:  # a signal during the lines above
            self.interrupted = self.pending
        if self.interrupted is not None:
            return 2
        if self.crashed is not None:
            return 1
        if self.unable and not failed:
            emit(f"smoke: {self.unable}", error=True)
            return 2
        return 1 if failed else 0

    def window_facts(self) -> dict[str, object] | None:
        """What is true about the window step right now, observed (None: the step never began to own anything). The
        process this run started is looked at with poll() (it is this script's own child, so its pid cannot have been
        reused), its process group with a null signal, hold.json on disk."""
        run = self.window_run
        if run is None:
            return None
        process = run.process
        running = process is not None and process.poll() is None
        group = False
        if process is not None and process.pid > 1 and not running:
            try:
                os.killpg(process.pid, 0)
                group = True
            except (ProcessLookupError, PermissionError):
                group = False
        return {"started": process is not None, "pid": process.pid if process is not None else None, "appRunning": running,
                "groupRunning": group, "keptOnPurpose": run.keep, "holdFile": run.hold_file.exists(),
                "cleanupDone": run.done, "cleanupProblems": self.cleanup_problems}

    def interruption_message(self, facts: dict[str, object] | None = None) -> str:
        """What is true after an interruption, from what is observed (see window_facts), not from the code path taken."""
        name = signal.Signals(self.interrupted).name
        if facts is None:
            facts = self.window_facts()
        owed = not self.render_cleaned or (facts is not None and not facts["cleanupDone"])
        if owed:
            done = "the clean-up did not run to its end"
        elif self.cleanup_problems:
            done = "the clean-up is not complete (see the notes above)"
        else:
            done = "the clean-up is done"
        if facts is None:
            return f"smoke: interrupted by {name}; no window had been opened and {done}"
        pid = facts["pid"]
        if not facts["started"]:
            return f"smoke: interrupted by {name}; no app had been started and {done}"
        hold_note = f"; {self.work / 'hold.json'} is still there" if facts["holdFile"] and not facts["keptOnPurpose"] else ""
        if facts["appRunning"] and facts["keptOnPurpose"]:
            return (f"smoke: interrupted by {name}; the app was left running on purpose by --hold as pid {pid} "
                    f"(stop it with: --release {self.work}); {done}")
        if facts["appRunning"]:
            return (f"smoke: interrupted by {name}; the app is STILL RUNNING as pid {pid} and was not stopped "
                    f"(stop it yourself: kill {pid}); {done}{hold_note}")
        if facts["groupRunning"]:
            return (f"smoke: interrupted by {name}; the app's main process is gone but processes it started are still running in its "
                    f"process group {pid} (stop them yourself: kill -KILL -- -{pid}); {done}{hold_note}")
        if facts["keptOnPurpose"]:
            return (f"smoke: interrupted by {name}; the app that --hold left running as pid {pid} is not running any more; {done}"
                    f"{'; --release ' + str(self.work) + ' cleans up what is left' if facts['holdFile'] else ''}")
        return f"smoke: interrupted by {name}; the app is stopped and {done}{hold_note}"

    def run_steps(self) -> None:
        self.step("version", self.version)
        self.step("media", self.media)
        if self.results[-1]["status"] == "ok":
            self.step("capabilities", self.capabilities)
            self.step("inspect", self.inspect)
            self.step("refusal", self.refusal)
            if self.surfaces:
                self.step("render", self.render)
            if self.gui:
                if all(result["status"] == "ok" for result in self.results):
                    self.step("window", self.window)
                else:
                    self.results.append({"step": "window", "status": "skip", "detail": "an earlier step failed first", "seconds": 0})
                    print("skip window        an earlier step failed first", flush=True)

    def write_summary(self) -> None:
        failed = [result for result in self.results if result["status"] == "FAIL"]
        skipped = [result for result in self.results if result["status"] == "skip"]
        passed = [result for result in self.results if result["status"] == "ok"]
        summary: dict[str, object] = {"binary": str(self.binary), "passed": len(passed), "failed": len(failed), "skipped": len(skipped),
                                      "steps": self.results}
        if self.interrupted is not None:
            summary["interrupted"] = signal.Signals(self.interrupted).name
        facts = self.window_facts()
        if facts is not None:
            summary["windowFacts"] = facts
            if facts["appRunning"] and facts["keptOnPurpose"]:
                summary["leftRunningPid"] = facts["pid"]
        if self.crashed is not None:
            summary["crashed"] = self.crashed
        if self.unable:
            summary["unable"] = self.unable
        if self.render_pictures:
            summary["renderPictures"] = self.render_pictures
        if self.window_ran:
            summary["stateFile"] = str(self.state_file)
            summary["mpvLog"] = str(self.mpv_log)
            summary["windowLog"] = str(self.work / "window.log")
        try:
            (self.work / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        except (OSError, ValueError, TypeError) as error:
            emit(f"smoke: cannot write summary.json: {error}", error=True)


# ---- helpers ------------------------------------------------------------------------------------

def filesystem_form(text: str) -> str:
    """The spelling `URL.path` gives on macOS: canonical decomposition (é becomes e + U+0301, Hangul syllables
    and voiced kana are taken apart) except in the ranges the file system leaves alone. A plain NFD differs
    from it only for those ranges (for example U+2126 OHM SIGN and U+212B ANGSTROM SIGN)."""
    pieces: list[str] = []
    run: list[str] = []
    for character in text:
        if any(low <= ord(character) <= high for low, high in UNDECOMPOSED_RANGES):
            pieces.append(unicodedata.normalize("NFD", "".join(run)))
            run = []
            pieces.append(character)
        else:
            run.append(character)
    pieces.append(unicodedata.normalize("NFD", "".join(run)))
    return "".join(pieces)


def suite_for(path_text: str) -> str:
    return "flayer.system.tests.ui." + hashlib.sha256(path_text.encode("utf-8")).digest()[:12].hex()


def defaults_suite(data_root: Path) -> str:
    """The preferences domain the isolated start derives from its data folder (FlayerUITestSupport.swift hashes
    rootURL.path, which is the file-system form of the path, not the text this script holds)."""
    return suite_for(filesystem_form(str(data_root)))


def defaults_suite_names(data_root: Path) -> list[str]:
    """The domain above first, then the names the other spellings of the same path would give (the path as given,
    plain NFD): the clean-up removes every one of them, so a macOS that spells a path differently from the one
    this was checked on still leaves nothing behind. All of them match the strict pattern; for an ASCII path
    there is only one name."""
    text = str(data_root)
    names = [suite_for(filesystem_form(text)), suite_for(text), suite_for(unicodedata.normalize("NFD", text))]
    return list(dict.fromkeys(names))


def remove_defaults_suite(suite: str) -> None:
    """The scratch home does not redirect preferences, so the isolated start leaves one small domain in
    the real preferences folder. Remove exactly that one."""
    if not SUITE_PATTERN.fullmatch(suite):
        return
    subprocess.run(["defaults", "delete", suite], capture_output=True, check=False)
    # `defaults delete` empties the domain but leaves an empty property list behind.
    (Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library" / "Preferences" / f"{suite}.plist").unlink(missing_ok=True)


def remove_defaults_suites(names: list[str]) -> None:
    for name in names:
        remove_defaults_suite(name)


def ps_environment() -> dict[str, str]:
    """The caller's environment with the locale and the time zone fixed, for every `ps` run."""
    environment = {key: value for key, value in os.environ.items() if key != "LANG" and not key.startswith("LC_")}
    environment["LC_ALL"] = PS_LOCALE
    environment["TZ"] = PS_TIME_ZONE
    return environment


def process_field(pid: int, field: str) -> str | None:
    """One `ps` field of a process, whitespace normalised; None when there is no such process. Run under a fixed
    locale and time zone, so the start time and the command text do not depend on who asks (see PS_LOCALE)."""
    raw = subprocess.run(["ps", "-ww", "-o", f"{field}=", "-p", str(pid)], capture_output=True, check=False, env=ps_environment()).stdout
    text = squeeze(raw.decode("utf-8", errors="surrogateescape"))
    return text or None


def signal_app(pid: int, signum: int) -> None:
    """Signal the app's own process group when it leads one (it was started in a session of its own), else the process."""
    if pid <= 1:
        return
    try:
        if os.getpgid(pid) == pid:
            os.killpg(pid, signum)
        else:
            os.kill(pid, signum)
    except (ProcessLookupError, PermissionError):
        pass


def bundle_identifier(bundle: Path) -> str:
    plist = bundle / "Contents" / "Info.plist"
    try:
        identifier = plistlib.loads(plist.read_bytes()).get("CFBundleIdentifier")
    except (OSError, plistlib.InvalidFileException, ValueError, AttributeError) as error:
        raise StepFailure(f"cannot read CFBundleIdentifier from {plist}: {type(error).__name__}: {one_line(error)}") from error
    if not isinstance(identifier, str) or not BUNDLE_ID_PATTERN.fullmatch(identifier):
        raise StepFailure(f"{plist} has no usable CFBundleIdentifier ({identifier!r})")
    return identifier


def read_frames(domain: str) -> dict[str, object]:
    """Every `NSWindow Frame ...` key of a preferences domain. A missing domain has none."""
    result = subprocess.run(["defaults", "export", domain, "-"], capture_output=True, check=False)
    if result.returncode != 0 or not result.stdout.strip():
        return {}
    try:
        data = plistlib.loads(result.stdout)
    except (plistlib.InvalidFileException, ValueError) as error:
        raise StepFailure(f"cannot parse the preferences of {domain}: {one_line(error)}") from error
    frames = {key: value for key, value in data.items() if isinstance(key, str) and key.startswith(FRAME_KEY_PREFIX)}
    for key, value in frames.items():
        if not isinstance(value, (str, int, float, bool)):
            raise StepFailure(f"the preference {key!r} of {domain} has a {type(value).__name__} value; it could not be put back")
    return frames


def restore_frames(domain: str, before: dict[str, object]) -> list[str]:
    """Put the `NSWindow Frame ...` keys of a domain back to `before`: rewrite changed values, delete added keys.
    No other key is touched. Returns what could not be restored."""
    if not BUNDLE_ID_PATTERN.fullmatch(domain):
        return [f"unusable domain {domain!r}"]
    now = read_frames(domain)
    for key in now:
        if key not in before:
            subprocess.run(["defaults", "delete", domain, key], capture_output=True, check=False)
    for key, value in before.items():
        if key in now and now[key] == value and type(now[key]) is type(value):
            continue
        if isinstance(value, bool):
            typed = ["-bool", "true" if value else "false"]
        elif isinstance(value, int):
            typed = ["-int", str(value)]
        elif isinstance(value, float):
            typed = ["-float", repr(value)]
        else:
            typed = ["-string", str(value)]
        subprocess.run(["defaults", "write", domain, key, *typed], capture_output=True, check=False)
    after = read_frames(domain)
    return [f"{key!r} is not as before" for key in sorted(set(before) | set(after)) if after.get(key) != before.get(key)]


def count_pictures(output: Path) -> dict[str, int]:
    """Pictures per surface, from the renderer's own index (index.json lists one entry per picture)."""
    counts: dict[str, int] = {}
    try:
        entries = json.loads((output / "index.json").read_text(encoding="utf-8"))["pictures"]
        for entry in entries:
            counts[str(entry["surface"])] = counts.get(str(entry["surface"]), 0) + 1
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise StepFailure(f"cannot read {output / 'index.json'}: {type(error).__name__}: {one_line(error)}") from error
    return counts


def command_is(command: str, binary: str) -> bool:
    """The command line of a process is the binary (its first argument, whole), directly or run by /bin/sh as a script.
    `command` is `ps` text (control characters escaped, runs of white space collapsed), so the binary is put into the
    same spelling first (ps_spelling); a path with two spaces or a tab in it then compares equal to what `ps` shows."""
    command, binary = squeeze(command), ps_spelling(binary)
    for prefix in (binary, f"/bin/sh {binary}"):
        if command == prefix or command.startswith(prefix + " "):
            return True
    return False


def validated_hold(held: object) -> dict:
    """The fields of hold.json that decide what gets signalled. Raises ValueError saying what is wrong."""
    if not isinstance(held, dict):
        raise ValueError("hold.json is not a JSON object")
    pid = held.get("pid")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 1:
        raise ValueError(f"pid {pid!r} is not an integer greater than 1")
    binary = held.get("binary")
    if not isinstance(binary, str) or not binary or not binary.startswith("/"):
        raise ValueError(f"binary {binary!r} is not a non-empty absolute path")
    start = held.get("start")
    if not isinstance(start, str) or not start.strip():
        raise ValueError("no start time was recorded")
    command = held.get("command")
    if command is not None and (not isinstance(command, str) or not command):
        raise ValueError(f"command {command!r} is not text")
    bundle_id, frames = held.get("bundleId"), held.get("windowFrames")
    if bundle_id is not None and (not isinstance(bundle_id, str) or not BUNDLE_ID_PATTERN.fullmatch(bundle_id)):
        raise ValueError(f"bundleId {bundle_id!r} is not usable")
    if bundle_id is not None and (not isinstance(frames, dict) or not all(
            isinstance(key, str) and key.startswith(FRAME_KEY_PREFIX) and isinstance(value, (str, int, float, bool)) for key, value in frames.items())):
        raise ValueError("windowFrames is not a table of NSWindow Frame keys")
    return {"pid": pid, "binary": binary, "start": squeeze(start), "command": command, "bundleId": bundle_id,
            "frames": frames if bundle_id is not None else {}}


def release(work: Path) -> int:
    record = work / "hold.json"
    try:
        held = json.loads(record.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        print(f"smoke: nothing to release in {work} ({error})", file=sys.stderr)
        return 2
    suites = [name for name in ([held.get("suite")] + (held.get("suiteAlternatives") if isinstance(held.get("suiteAlternatives"), list) else []))
              if isinstance(name, str)] if isinstance(held, dict) else []
    try:
        fields = validated_hold(held)
    except ValueError as error:
        print(f"smoke: {record} is not a usable record ({error}); nothing was signalled", file=sys.stderr)
        remove_defaults_suites(suites)
        record.unlink(missing_ok=True)
        return 1

    pid, binary = fields["pid"], fields["binary"]
    start, command = process_field(pid, "lstart"), process_field(pid, "command")
    refusal: str | None = None  # the original is gone: clean up
    alive_mismatch: str | None = None  # the same process is there but does not look like the app: touch nothing
    if start is None or command is None:
        refusal = f"pid {pid} is not running any more"
    elif start != fields["start"]:
        refusal = f"pid {pid} started at {start}, not at {fields['start']}: it is another process now"
    elif fields["command"] is not None and command != squeeze(fields["command"]):
        alive_mismatch = f"pid {pid} runs {command!r}, not the recorded {fields['command']!r}"
    elif not command_is(command, binary):
        alive_mismatch = f"pid {pid} runs {command!r}, not {binary}"
    if alive_mismatch is not None:
        print(f"smoke: {alive_mismatch}; it has the recorded start time ({fields['start']}), so it may still be the app: "
              f"nothing was signalled and nothing was cleaned up (hold.json, the window frames and the preference domain are left as they are). "
              f"If pid {pid} is the app, stop it yourself; once it is gone, run --release again to clean up.", file=sys.stderr)
        return 1

    status = 0
    if refusal is None:
        signal_app(pid, signal.SIGTERM)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and process_field(pid, "lstart") == start:
            time.sleep(0.2)
        if process_field(pid, "lstart") == start:
            signal_app(pid, signal.SIGKILL)
            emit("note: the app ignored SIGTERM for 10 s and was killed")
        emit(f"smoke: quit pid {pid}")
    else:
        emit(f"smoke: {refusal}; nothing was signalled; the original is no longer running, so the clean-up is done", error=True)
        status = 1
    if fields["bundleId"] is not None:
        try:
            problems = restore_frames(fields["bundleId"], fields["frames"])
        except StepFailure as failure:
            problems = [one_line(failure)]
        if problems:
            emit(f"note: window frame preferences of {fields['bundleId']} not fully restored: {'; '.join(problems)}")
            status = 1
    remove_defaults_suites(suites)
    record.unlink(missing_ok=True)
    return status


def png_size(png: Path) -> tuple[int, int]:
    """Width and height from the PNG header."""
    with png.open("rb") as handle:
        head = handle.read(33)
    if len(head) < 24 or head[:8] != PNG_SIGNATURE or head[12:16] != b"IHDR":
        raise StepFailure("the frame file is not a PNG")
    width, height = struct.unpack(">II", head[16:24])
    return width, height


def picture_problem(png: Path) -> str | None:
    """Why a file cannot be a picture the renderer drew (no PNG signature, no IHDR header, a width or height of
    zero, empty, unreadable), or None. Only the header is read: this does not judge what the picture shows."""
    try:
        with png.open("rb") as handle:
            head = handle.read(33)
    except OSError as error:
        return f"cannot be read ({error.strerror or type(error).__name__})"
    if not head:
        return "is empty"
    if head[:8] != PNG_SIGNATURE:
        return "has no PNG signature"
    if len(head) < 24 or head[8:16] != b"\x00\x00\x00\rIHDR":
        return "has no IHDR header"
    width, height = struct.unpack(">II", head[16:24])
    if width == 0 or height == 0:
        return f"is {width}x{height}"
    return None


def distinct_bytes(png: Path) -> int:
    """Number of different byte values in the picture data. A blank frame has only a handful."""
    data = png.read_bytes()
    if data[:8] != PNG_SIGNATURE:
        raise StepFailure("the frame file is not a PNG")
    offset, packed = 8, bytearray()
    while offset + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[offset:offset + 8])
        if kind == b"IDAT":
            packed += data[offset + 8:offset + 8 + length]
        offset += 12 + length
    try:
        return len(set(zlib.decompress(bytes(packed))))
    except zlib.error as error:
        raise StepFailure("the frame file is a damaged PNG") from error


def parse(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Smoke test of a built Flayer. Exit status: 0 all requested steps passed, 1 a step failed "
                                                 "or --release refused, 2 it could not do what was asked (including a signal).")
    parser.add_argument("--binary", default=None,
                        help="the executable (default: <repository>/.build/debug/Flayer); for a packaged app give Flayer.app/Contents/MacOS/Flayer")
    parser.add_argument("--work", help="a new, empty directory for everything this run writes (default: <repository>/.build/verify/<time>-<pid>)")
    parser.add_argument("--surface", action="append", metavar="GLOB",
                        help="also render these interface surfaces in both appearances; may be repeated; every picture must be a PNG with a size")
    parser.add_argument("--language", metavar="CODE", help="with --surface: render in this language (de, ru, pt-BR, ja, ...)")
    parser.add_argument("--size", metavar="WxH", help="with --surface: window size in points for the surfaces that follow the window")
    parser.add_argument("--gui", action="store_true",
                        help="also open the real window, isolated and silent; it takes keyboard focus for a few seconds")
    parser.add_argument("--gui-seconds", type=float, default=5, help="how long playback may take to advance (default 5)")
    parser.add_argument("--clip-seconds", type=int, default=None,
                        help="length of the generated clip (default 8, or 600 with --seed; use a longer one with --hold)")
    parser.add_argument("--seed", choices=["pages"], help="with --gui: open the window on the app's sample content instead of the clip")
    parser.add_argument("--page", choices=SEED_PAGES, help="with --seed: the first page (default home)")
    parser.add_argument("--window-timeout", type=float, default=20,
                        help="how long the window and the start of playback may each take (default 20)")
    parser.add_argument("--hold", action="store_true",
                        help="with --gui: leave the window running for driving; finish with --release WORK_DIR (an interruption then names the pid left running)")
    parser.add_argument("--release", metavar="WORK_DIR",
                        help="quit a window left by --hold and clean up, then exit; signals only a process whose pid, start time and command "
                             "match hold.json (compared under a fixed locale and time zone); if the pid is gone or is another process the "
                             "clean-up is done and the status is 1; if the same process still runs with another command line nothing is "
                             "signalled or cleaned up and the status is 1")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="ffmpeg used to make the clip (default: from PATH)")
    args = parser.parse_args(argv)
    if args.release:
        return args
    if args.hold and not args.gui:
        parser.error("--hold needs --gui")
    if args.seed and not args.gui:
        parser.error("--seed needs --gui")
    if args.page and not args.seed:
        parser.error("--page needs --seed")
    if (args.language or args.size) and not args.surface:
        parser.error("--language and --size only apply to --surface")
    if args.language is not None and not re.fullmatch(r"[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*", args.language):
        parser.error(f"--language {args.language!r} is not a language code")
    if args.size is not None and not re.fullmatch(r"\d{1,5}[xX]\d{1,5}", args.size):
        parser.error(f"--size {args.size!r} is not WxH in points")
    return args


if __name__ == "__main__":
    arguments = parse(sys.argv[1:])
    if arguments.release:
        sys.exit(release(Path(arguments.release).resolve()))
    status = Smoke(arguments).main()
    try:
        sys.stdout.flush()
    except (OSError, ValueError):  # the reader of standard output has gone: keep the exit status instead of Python's 120
        with contextlib.suppress(OSError):
            os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
    sys.exit(status)
