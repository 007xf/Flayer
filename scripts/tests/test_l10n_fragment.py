"""Integration tests: invoke the real CLI in an isolated miniature checkout."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
LANGS = "en zh-Hant ja ko es fr de pt-BR ru".split()


class FragmentTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        for script in ("flayer_l10n_block.py", "flayer_l10n_fragment.py"):
            shutil.copyfile(SCRIPTS / script, self.scripts / script)
        self.cli = self.scripts / "flayer_l10n_fragment.py"
        self.frags = self.root / "docs/l10n-fragments"
        self.frags.mkdir(parents=True)
        self.tables = self.root / "Sources/Flayer/Resources/Localization"
        self.tables.mkdir(parents=True)
        for lang in LANGS:
            # An escaped value, nested decoy section, different indentation,
            # untouched trailing section, CRLF and no final newline.
            self.table(lang).write_bytes((
                '{\r\n "before": {"strings": {}},\r\n "strings": {\r\n'
                '    "已有": "\\u0061"\r\n },\r\n "after": 123\r\n}'
            ).encode())

    def table(self, lang):
        return self.tables / (lang + ".json")

    def snapshot(self):
        return {p.name: p.read_bytes() for p in self.tables.iterdir()}

    def cli_run(self, *args, ok=True):
        env = dict(os.environ, HOME=str(self.root), CFFIXED_USER_HOME=str(self.root))
        r = subprocess.run([sys.executable, "-I", "-B", str(self.cli), *args],
                           cwd=self.root, env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode == 0, ok, r.stdout + r.stderr)
        return r.stdout if ok else r.stderr

    def row(self, key):
        return {"key": key, "translations": {lang: f"{lang} {key}" for lang in LANGS}}

    def fragment(self, name, *entries):
        (self.frags / (name + ".json")).write_text(
            json.dumps({"entries": entries}, ensure_ascii=False), encoding="utf-8")

    def rejected(self, message):
        before = self.snapshot()
        self.assertIn(message, self.cli_run("--check", ok=False))
        self.assertIn(message, self.cli_run("--apply", ok=False))
        self.assertEqual(self.snapshot(), before)

    def test_check_then_append_exact_bytes_and_idempotent(self):
        self.fragment("a", self.row("乙"))
        self.fragment("z", self.row("一"))
        self.fragment("b", self.row('括号 } 与 "%@"'))
        old = self.snapshot()
        self.assertIn("pending: 3", self.cli_run("--check"))
        self.assertEqual(self.snapshot(), old)
        self.table("en").chmod(0o640)
        self.assertIn("appended: 3", self.cli_run("--apply"))
        for lang in LANGS:
            values = [self.row(k) for k in sorted(["乙", "一", '括号 } 与 "%@"'])]
            extra = "".join(",\r\n    " + json.dumps(r["key"], ensure_ascii=False) + ": "
                            + json.dumps(r["translations"][lang], ensure_ascii=False) for r in values)
            marker = b'"\\u0061"'
            expected = old[lang + ".json"].replace(marker, marker + extra.encode())
            self.assertEqual(self.table(lang).read_bytes(), expected)
        self.assertEqual(self.table("en").stat().st_mode & 0o777, 0o640)
        done = self.snapshot()
        self.assertIn("pending: 0", self.cli_run("--check"))
        self.assertIn("appended: 0", self.cli_run("--apply"))
        self.assertEqual(self.snapshot(), done)

    def test_duplicate_across_fragments(self):
        self.fragment("a", self.row("甲"))
        self.fragment("b", self.row("甲"))
        self.rejected("duplicate fragment key")

    def test_duplicate_json_member(self):
        (self.frags / "one.json").write_text('{"entries":[],"entries":[]}', encoding="utf-8")
        self.rejected("duplicate key")

    def test_all_nine_nonempty_translations(self):
        row = self.row("甲")
        del row["translations"]["ru"]
        self.fragment("a", row)
        self.rejected("exactly")
        row["translations"]["ru"] = "   "
        self.fragment("a", row)
        self.rejected("nonempty")

    def test_placeholder_numbered_reorder_and_escaped_percent(self):
        row = self.row("用 %@，%ld，%%")
        row["translations"]["ru"] = "%2$ld; %1$@; %%"
        self.fragment("a", row)
        self.assertIn("pending: 1", self.cli_run("--check"))
        self.assertIn("appended: 1", self.cli_run("--apply"))
        self.assertIn("pending: 0", self.cli_run("--check"))

    def test_placeholder_slot_and_conversion_mismatches(self):
        for key, wrong in (
            ("标题 %@：%d 项", "%d: %@"),                # same count, wrong order
            ("编号 %lld", "%d"), ("数量 %u", "%d"),      # length and signedness
            ("时长 %.1f", "%s"), ("标题 %s", "%@"),      # float, C string, object
            ("宽度 %@ × %@", "%1$@ × %1$@"),           # silently drops slot 2
            ("标题 %@", "%0$@"), ("标题 %@", "%2$@"),   # zero / gap
            ("进度 %@ %d", "%1$@ %d"),                  # mixed translation
            ("进度 %1$@ %d", "%1$@ %2$d"),             # mixed source
            ("进度 %@ %d", "%@"), ("进度 %@", "%@ %d"),
            ("颜色 %%d", "%d"),                         # escaped d is literal
        ):
            with self.subTest(key=key, wrong=wrong):
                row = self.row(key)
                row["translations"]["ru"] = wrong
                self.fragment("a", row)
                self.rejected("placeholder")

    def test_placeholder_stars_take_slots_and_fixed_precision_does_not(self):
        row = self.row("宽度 / 精度 %*.*f：%@")
        row["translations"]["ru"] = "%4$@: %3$*1$.*2$f"
        numeric = self.row("小数 %+.2f：%lld")
        numeric["translations"]["ru"] = "%2$lld: %1$.3f"
        self.fragment("a", row, numeric)
        self.assertIn("pending: 2", self.cli_run("--check"))
        for wrong in ("%4$@: %3$*2$.*1$f", "%4$@: %3$*.*2$f", "%.*f %@"):
            with self.subTest(wrong=wrong):
                row["translations"]["ru"] = wrong
                self.fragment("a", row)
                self.rejected("placeholder")

    def test_plain_percent_and_adjacent_escapes(self):
        row = self.row("电量 100%")
        row["translations"]["en"] = "100% charged"
        complete = self.row("100% 完成")
        complete["translations"]["en"] = "100% complete"
        complete["translations"]["ja"] = "100% done"
        literal = self.row("示例 %%d / %%@ / %%%@")
        literal["translations"]["en"] = "Literal %%@ and %%d: %@"
        self.fragment("a", row, complete, literal)
        self.assertIn("pending: 3", self.cli_run("--check"))

    def test_parameterized_unescaped_percent_and_decorated_object_directives_rejected(self):
        for key, wrong in (
            # Unescaped bare % in parameterized format strings must fail (source or translation).
            ("进度 %@", "100% done %@"),
            ("进度 %@", "50% %@"),
            ("进度 %@", "50% done"),
            ("100% 完成 %@", "100% done %@"),
            ("进度 %@ 50%", "Progress %@ 50%"),
            # Decorated or invalid object placeholders and unsupported directives must fail.
            ("标题 %@", "%-@"),
            ("标题 %@", "%+@"),
            ("标题 %@", "%10@"),
            ("标题 %@", "%.2@"),
            ("标题 %@", "%l@"),
            ("标题 %@", "%0$@"),
            ("标题 %@", "%01$@"),
            ("标题 %@", "%1$-@"),
            ("标题 %@", "%1$10@"),
            ("标题 %@", "%*@"),
            ("标题 %@", "%z"),
            ("标题 %@", "% d"),
            ("标题 %-@", "%-@"),
            ("标题 %10@", "%10@"),
            ("标题 %0$@", "%0$@"),
            ("标题 %01$@", "%01$@"),
            ("标题 %l@", "%l@"),
            ("标题 %z", "%z"),
            ("差异 % d", "Difference: %1$d"),
            ("差异 % d", "Difference % d"),
            ("数量 %n", "%n"),
        ):
            with self.subTest(key=key, wrong=wrong):
                row = self.row(key)
                row["translations"]["en"] = wrong
                self.fragment("a", row)
                self.rejected("placeholder")

    def test_runtime_object_placeholder_count_parity_and_real_nine_tables_corpus(self):
        mod = runpy.run_path(str(SCRIPTS / "flayer_l10n_fragment.py"))
        sig = mod["placeholder_signature"]
        rt_count = mod["runtime_object_placeholder_count"]
        check_ph = mod["check_placeholders"]

        for fmt, expected_count in (
            ("plain 100% complete", 0),
            ("%%@ literal", 0),
            ("%@", 1),
            ("%%%@", 1),
            ("%2$@ after %1$@", 2),
            ("%%d / %%@ / %%%@ / %2$@", None),
        ):
            if expected_count is not None:
                self.assertEqual(rt_count(fmt), expected_count, fmt)
                self.assertEqual(len(sig(fmt)), expected_count, fmt)
            else:
                with self.assertRaises(ValueError):
                    sig(fmt)

        # Validate all 9 real localization tables (~4,925 x 9 = 44,325 entries) with 0 false positives.
        repo_root = SCRIPTS.parent
        tables_dir = repo_root / "Sources/Flayer/Resources/Localization"
        checked_entries = 0
        for lang in LANGS:
            path = tables_dir / f"{lang}.json"
            data = json.loads(path.read_text(encoding="utf-8"))["strings"]
            self.assertGreater(len(data), 4000, path.name)
            for key, value in data.items():
                check_ph(key, value, path.name)
                checked_entries += 1
        self.assertGreater(checked_entries, 40000)

    def test_existing_table_placeholder_mismatch_prevents_apply(self):
        for lang in LANGS:
            value = "%u" if lang == "ru" else "%lld"
            self.table(lang).write_text(json.dumps({"strings": {"计数 %lld": value}}),
                                        encoding="utf-8")
        self.fragment("a", self.row("新"))
        self.rejected("ru.json")

    def test_existing_conflict_is_not_overwritten(self):
        self.fragment("a", self.row("已有"))
        self.rejected("conflict")

    def test_partial_table_alignment(self):
        self.table("ru").write_text('{"strings":{}}', encoding="utf-8")
        self.fragment("first", self.row("新"))
        self.rejected("keys differ")

    def test_corrupt_last_table(self):
        self.table("ru").write_text('{"strings":{}, "strings":{}}', encoding="utf-8")
        self.fragment("first", self.row("新"))
        self.rejected("duplicate key")

    def test_empty_compact_section(self):
        for lang in LANGS:
            self.table(lang).write_text('{"x":0,"strings":{},"y":false}', encoding="utf-8")
        self.fragment("one", self.row("新"))
        self.cli_run("--apply")
        self.assertEqual(self.table("en").read_text(encoding="utf-8"),
                         '{"x":0,"strings":{"新": "en 新"},"y":false}')

    def test_init_exclusive_and_cannot_escape(self):
        self.assertIn("created", self.cli_run("--init", "task-42"))
        template = self.frags / "task-42.json"
        self.assertEqual(json.loads(template.read_bytes()), {"entries": []})
        self.cli_run("--init", "task-42", ok=False)
        self.cli_run("--init", "../escape", ok=False)
        self.assertFalse((self.frags.parent / "escape.json").exists())

    def test_failed_rename_restores_originals(self):
        self.fragment("one", self.row("新"))
        old = self.snapshot()
        rename = os.replace
        def interrupt(source, dest):
            if Path(source).name == "ja.json.new":
                raise OSError("simulated publication error")
            return rename(source, dest)
        with patch("os.replace", side_effect=interrupt), patch.object(sys, "argv", [str(self.cli), "--apply"]):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                runpy.run_path(str(self.cli), run_name="__main__")
        self.assertEqual(self.snapshot(), old)


if __name__ == "__main__":
    unittest.main()
