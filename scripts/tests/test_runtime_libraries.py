"""Unit tests for the pure parts of scripts/fetch-runtime-libraries.py and scripts/macho_audit.py.

Run: python3 -I scripts/tests/test_runtime_libraries.py   (the Swift test suite runs it too)
Only small fixtures are used; nothing is downloaded, extracted or signed.
"""
from __future__ import annotations

import importlib.util
import io
import pathlib
import sys
import tarfile
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


audit = load("flayer_macho_audit_test", "macho_audit.py")
fetch = load("flayer_fetch_runtime_test", "fetch-runtime-libraries.py")
sources = load("flayer_sources_table_test", "generate-sources-table.py")
PREFIX = "/work/runtime/prefix"

OTOOL_DYLIB = """libfoo.1.dylib:
Load command 0
      cmd LC_ID_DYLIB
  cmdsize 72
     name @@HOMEBREW_PREFIX@@/opt/foo/lib/libfoo.1.dylib (offset 24)
Load command 1
          cmd LC_BUILD_VERSION
      cmdsize 32
     platform 1
        minos 15.0
          sdk 15.4
Load command 2
          cmd LC_LOAD_DYLIB
      cmdsize 72
         name @@HOMEBREW_CELLAR@@/bar/2.0/lib/libbar.2.dylib (offset 24)
Load command 3
          cmd LC_LOAD_WEAK_DYLIB
         name /usr/lib/libz.1.dylib (offset 24)
Load command 4
          cmd LC_LOAD_DYLIB
         name @rpath/libbaz.dylib (offset 24)
Load command 5
          cmd LC_RPATH
      cmdsize 40
         path @loader_path/../lib (offset 12)
"""


class MachOParsing(unittest.TestCase):
    def test_load_commands(self):
        info = audit.parse_load_commands(OTOOL_DYLIB)
        self.assertEqual(info["id"], "@@HOMEBREW_PREFIX@@/opt/foo/lib/libfoo.1.dylib")
        self.assertEqual(info["minos"], "15.0")
        self.assertEqual(info["deps"], [("@@HOMEBREW_CELLAR@@/bar/2.0/lib/libbar.2.dylib", False), ("/usr/lib/libz.1.dylib", True), ("@rpath/libbaz.dylib", False)])
        self.assertEqual(info["rpaths"], ["@loader_path/../lib"])

    def test_old_style_version_command(self):
        info = audit.parse_load_commands("Load command 0\n      cmd LC_VERSION_MIN_MACOSX\n  cmdsize 16\n  version 10.13\n      sdk 12.0\n")
        self.assertEqual(info["minos"], "10.13")

    def test_architecture_and_fat_detection(self):
        self.assertEqual(audit.macho_arch(b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01"), "arm64")
        self.assertEqual(audit.macho_arch(b"\xcf\xfa\xed\xfe\x07\x00\x00\x01"), "x86_64")
        self.assertIsNone(audit.macho_arch(b"\xca\xfe\xba\xbe\x00\x00\x00\x02"))
        self.assertTrue(audit.is_fat_macho(b"\xca\xfe\xba\xbe\x00\x00\x00\x02"))
        self.assertFalse(audit.is_fat_macho(b"\xca\xfe\xba\xbe\x00\x00\x00\x34"), "a Java class file (version 52) is not a fat Mach-O file")

    def test_versions_compare_numerically(self):
        self.assertTrue(audit.version_exceeds("15.1", "15.0"))
        self.assertTrue(audit.version_exceeds("26.0", "15.4"))
        self.assertFalse(audit.version_exceeds("15.0", "15.0"))
        self.assertFalse(audit.version_exceeds("11.0", "15.0"))
        self.assertTrue(audit.version_exceeds("100.0", "15.0"), "no string comparison")
        with self.assertRaises(audit.AuditError):
            audit.parse_version("fifteen")


class MinimumChecks(unittest.TestCase):
    def test_slice_checks(self):
        self.assertEqual(audit.check_slice("a", "arm64", "15.0", "15.0"), [])
        self.assertIn("above the claimed 15.0", audit.check_slice("b", "arm64", "26.0", "15.0")[0])
        self.assertIn("expected arm64", audit.check_slice("c", "x86_64", "11.0", "15.0")[0])
        self.assertIn("no minimum", audit.check_slice("d", "arm64", None, "15.0")[0])

    def test_summary_orders_by_version(self):
        entries = [{"path": "a", "slices": [{"arch": "arm64", "minos": "15.0"}]}, {"path": "b", "slices": [{"arch": "arm64", "minos": "11.0"}]},
                   {"path": "c", "slices": [{"arch": "arm64", "minos": "15.0"}]}]
        self.assertEqual(list(audit.summarise(entries).items()), [("11.0 / arm64", 1), ("15.0 / arm64", 2)])
        self.assertEqual(audit.highest_minimum(entries), "15.0")
        self.assertEqual(audit.check_inventory(entries, "15.0"), [])
        self.assertEqual(len(audit.check_inventory(entries, "11.0")), 2)


class Relocation(unittest.TestCase):
    def test_placeholders_become_prefix_paths(self):
        exists = lambda p: True
        r = fetch.rewrite_reference
        self.assertEqual(r("@@HOMEBREW_PREFIX@@/opt/foo/lib/libfoo.dylib", PREFIX, PREFIX + "/Cellar/x/1/lib/libx.dylib", [], exists), PREFIX + "/opt/foo/lib/libfoo.dylib")
        self.assertEqual(r("@@HOMEBREW_CELLAR@@/bar/2.0/lib/libbar.dylib", PREFIX, PREFIX + "/Cellar/x/1/lib/libx.dylib", [], exists), PREFIX + "/Cellar/bar/2.0/lib/libbar.dylib")
        self.assertEqual(r("/usr/lib/libSystem.B.dylib", PREFIX, "f", [], exists), "/usr/lib/libSystem.B.dylib")
        self.assertEqual(r("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", PREFIX, "f", [], exists), "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit")

    def test_rpath_dependencies_resolve_through_run_paths(self):
        tool = PREFIX + "/Cellar/ffmpeg/9/bin/ffmpeg"
        seen = []

        def exists(path):
            seen.append(path)
            return path == PREFIX + "/Cellar/ffmpeg/9/lib/libavcodec.63.dylib"

        self.assertEqual(fetch.rewrite_reference("@rpath/libavcodec.63.dylib", PREFIX, tool, ["@loader_path/../lib"], exists), PREFIX + "/Cellar/ffmpeg/9/lib/libavcodec.63.dylib")
        with self.assertRaises(fetch.Failure):
            fetch.rewrite_reference("@rpath/libmissing.dylib", PREFIX, tool, ["@loader_path/../lib"], lambda p: False)

    def test_references_outside_the_prefix_are_refused(self):
        for bad in ["/opt/homebrew/opt/x/lib/libx.dylib", "/usr/local/lib/libx.dylib", "/Library/Frameworks/Python.framework/Python", "@loader_path/../../../../../etc/libx.dylib"]:
            with self.assertRaises(fetch.Failure, msg=bad):
                fetch.rewrite_reference(bad, PREFIX, PREFIX + "/Cellar/x/1/lib/libx.dylib", [], lambda p: True)

    def test_plan_for_a_library(self):
        info = audit.parse_load_commands(OTOOL_DYLIB)
        file_path = PREFIX + "/Cellar/foo/1/lib/libfoo.1.dylib"
        plan = fetch.plan_relocation(info, PREFIX, file_path, exists=lambda p: p == PREFIX + "/Cellar/foo/1/lib/libbaz.dylib")
        self.assertEqual(plan["id"], PREFIX + "/opt/foo/lib/libfoo.1.dylib")
        self.assertIn(("@@HOMEBREW_CELLAR@@/bar/2.0/lib/libbar.2.dylib", PREFIX + "/opt/bar/lib/libbar.2.dylib"), plan["changes"])
        self.assertIn(("@rpath/libbaz.dylib", PREFIX + "/opt/foo/lib/libbaz.dylib"), plan["changes"])
        self.assertEqual(plan["delete_rpaths"], ["@loader_path/../lib"])
        self.assertFalse(any(old == "/usr/lib/libz.1.dylib" for old, _ in plan["changes"]), "system libraries stay")

    def test_text_placeholders(self):
        data = b"prefix=@@HOMEBREW_CELLAR@@/ffmpeg/9\nlibdir=@@HOMEBREW_PREFIX@@/lib\n"
        out = fetch.substitute_placeholders(data, PREFIX)
        self.assertEqual(out, ("prefix=%s/Cellar/ffmpeg/9\nlibdir=%s/lib\n" % (PREFIX, PREFIX)).encode())
        self.assertNotIn(b"@@HOMEBREW", out)

    def test_opt_spelling(self):
        self.assertEqual(fetch.opt_form(PREFIX + "/Cellar/ffmpeg/9.0.2_1/lib/libavutil.61.dylib", PREFIX), PREFIX + "/opt/ffmpeg/lib/libavutil.61.dylib")
        self.assertEqual(fetch.opt_form("/usr/lib/libz.dylib", PREFIX), "/usr/lib/libz.dylib")


class ManifestChecks(unittest.TestCase):
    def entry(self, **kw):
        base = {"path": "Cellar/foo/1/lib/libfoo.dylib", "arch": "arm64", "minos": "15.0", "references": ["/usr/lib/libSystem.B.dylib", PREFIX + "/opt/bar/lib/libbar.dylib"],
                "unresolvedReferences": [], "inClosure": True}
        base.update(kw)
        return base

    def manifest(self, entries, build_only=False):
        return {"prefix": PREFIX, "formulae": {"foo": {"macho": entries, "buildOnly": build_only}}}

    def test_clean_manifest_passes(self):
        self.assertEqual(fetch.check_manifest(self.manifest([self.entry()]), "15.0"), [])

    def test_wrong_architecture_minimum_and_outside_references_fail(self):
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry(arch="x86_64")]), "15.0"))
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry(minos="26.0")]), "15.0"))
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry(references=["/opt/homebrew/lib/libx.dylib"])]), "15.0"))
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry(minos=None)]), "15.0"))

    def test_missing_files_matter_only_inside_the_bundle_closure(self):
        missing = {"unresolvedReferences": [PREFIX + "/opt/cairo/lib/libcairo.2.dylib"]}
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry(inClosure=True, **missing)]), "15.0"))
        self.assertEqual(fetch.check_manifest(self.manifest([self.entry(inClosure=False, **missing)]), "15.0"), [])

    def test_build_only_formulae_carry_no_binaries(self):
        self.assertEqual(fetch.check_manifest(self.manifest([], build_only=True), "15.0"), [])
        self.assertTrue(fetch.check_manifest(self.manifest([self.entry()], build_only=True), "15.0"))

    def test_closure_follows_references_from_the_roots(self):
        def entry(path, refs):
            return {"path": path, "references": refs}

        entries = [entry("Cellar/a/1/lib/liba.dylib", [PREFIX + "/opt/b/lib/libb.dylib"]), entry("Cellar/b/1/lib/libb.dylib", []), entry("Cellar/c/1/lib/libc.dylib", [])]
        real = lambda p: p.replace("/opt/b/", "/Cellar/b/1/").replace("/opt/a/", "/Cellar/a/1/")
        reached, problems = fetch.closure_of(entries, ["opt/a/lib/liba.dylib"], PREFIX, real)
        self.assertEqual(reached, {"Cellar/a/1/lib/liba.dylib", "Cellar/b/1/lib/libb.dylib"})
        self.assertEqual(problems, [])
        _reached, problems = fetch.closure_of(entries, ["opt/nothing/lib/x.dylib"], PREFIX, real)
        self.assertTrue(problems)

    def test_summary(self):
        manifest = {"formulae": {"a": {"macho": [{"minos": "15.0", "arch": "arm64"}, {"minos": "11.0", "arch": "arm64"}]}, "b": {"macho": [{"minos": "15.0", "arch": "arm64"}]}}}
        self.assertEqual(fetch.summarise_minimums(manifest), {"11.0 / arm64": 1, "15.0 / arm64": 2})


class RecordAndBottles(unittest.TestCase):
    SHA = "a" * 64

    def record(self, **over):
        item = {"version": "1.0", "bottle": {"tag": "arm64_sequoia", "sha256": self.SHA, "url": "https://ghcr.io/v2/homebrew/core/foo/blobs/sha256:" + self.SHA}}
        item.update(over)
        return {"formulae": {"foo": item}}

    def test_record_validation(self):
        self.assertEqual(fetch.validate_record(self.record(), "arm64_sequoia"), [])
        self.assertTrue(fetch.validate_record(self.record(), "arm64_tahoe"))
        bad_url = self.record()
        bad_url["formulae"]["foo"]["bottle"]["url"] = "https://example.com/foo.tar.gz"
        self.assertTrue(fetch.validate_record(bad_url, "arm64_sequoia"))
        wrong_sha = self.record()
        wrong_sha["formulae"]["foo"]["bottle"]["url"] = "https://ghcr.io/v2/homebrew/core/foo/blobs/sha256:" + "b" * 64
        self.assertTrue(fetch.validate_record(wrong_sha, "arm64_sequoia"))
        self.assertTrue(fetch.validate_record({"formulae": {"foo": {"version": "1"}}}, "arm64_sequoia"))
        build_only = {"buildOnly": {"hdr": self.record()["formulae"]["foo"]}}
        self.assertTrue(fetch.validate_record(build_only, "arm64_sequoia"), "a build-only formula needs its extract list")

    def test_member_checks(self):
        def member(name, kind=tarfile.REGTYPE, link=""):
            info = tarfile.TarInfo(name)
            info.type = kind
            info.linkname = link
            return info

        check = fetch.check_bottle_member
        check(member("foo/1.0/lib/libfoo.dylib"), "foo", "1.0")
        check(member("foo/1.0/lib/libfoo.dylib", tarfile.SYMTYPE, "libfoo.1.dylib"), "foo", "1.0")
        for bad in [member("/etc/passwd"), member("foo/1.0/../../evil"), member("other/1.0/x"), member("foo/2.0/x"),
                    member("foo/1.0/lib/x", tarfile.SYMTYPE, "../../../../etc/x"), member("foo/1.0/lib/x", tarfile.SYMTYPE, "/etc/x"),
                    member("foo/1.0/dev", tarfile.CHRTYPE)]:
            with self.assertRaises(fetch.Failure, msg=bad.name):
                check(bad, "foo", "1.0")

    def test_cache_lookup_accepts_homebrew_and_plain_names(self):
        with tempfile.TemporaryDirectory() as folder:
            base = pathlib.Path(folder)
            for name in ["abc--foo--1.0.arm64_sequoia.bottle.tar.gz", "foo--arm64_sequoia.tar.gz", "abc--foo--1.0.arm64_tahoe.bottle.tar.gz", "abc--foobar--1.0.arm64_sequoia.bottle.tar.gz", "openssl_at_4--arm64_sequoia.tar.gz"]:
                (base / name).write_bytes(b"x")
            found = sorted(f.name for f in fetch.candidate_cache_files("foo", "arm64_sequoia", [base]))
            self.assertEqual(found, ["abc--foo--1.0.arm64_sequoia.bottle.tar.gz", "foo--arm64_sequoia.tar.gz"])
            self.assertEqual([f.name for f in fetch.candidate_cache_files("openssl@4", "arm64_sequoia", [base])], ["openssl_at_4--arm64_sequoia.tar.gz"])

    def test_extract_only_selected_folders_and_refuse_a_wrong_version(self):
        with tempfile.TemporaryDirectory() as folder:
            base = pathlib.Path(folder)
            archive = base / "foo.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                for name, data in [("foo/1.0/include/a.h", b"h"), ("foo/1.0/lib/libfoo.dylib", b"binary"), ("foo/1.0/libexec/lib/python3.15/site-packages/foo/include/b.h", b"h")]:
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))
                link = tarfile.TarInfo("foo/1.0/libexec/out")
                link.type, link.linkname = tarfile.SYMTYPE, "../../../../outside"
                tar.addfile(link)
            cellar = base / "Cellar"
            fetch.extract_bottle(archive, "foo", {"version": "1.0"}, cellar, only=["include", "libexec/lib/*/site-packages/foo/include"])
            self.assertTrue((cellar / "foo/1.0/include/a.h").is_file())
            self.assertTrue((cellar / "foo/1.0/libexec/lib/python3.15/site-packages/foo/include/b.h").is_file())
            self.assertFalse((cellar / "foo/1.0/lib/libfoo.dylib").exists(), "folders that are not listed are not extracted")
            with self.assertRaises(fetch.Failure):
                fetch.extract_bottle(archive, "foo", {"version": "1.0"}, base / "Cellar2")  # the escaping link is refused when everything is extracted
            with self.assertRaises(fetch.Failure):
                fetch.extract_bottle(archive, "foo", {"version": "2.0"}, base / "Cellar3", only=["include"])


HEADER = """
#define NS_ASSUME_NONNULL_BEGIN
extern const CFStringRef kOldKey API_AVAILABLE(macos(10.12));
extern const CFStringRef kNewKey API_AVAILABLE(macos(26.0), ios(26.0));
/* a comment that mentions kCommentOnly API_AVAILABLE(macos(40.0)); */
void OldFunction(int x) API_AVAILABLE(macos(11.0));
void NewFunction(
    int x,
    int y) __API_AVAILABLE(macos(15.4));
void PlainFunction(void);
API_AVAILABLE(macos(26.0))
@interface NewClass : NSObject
- (void)member API_AVAILABLE(macos(10.0));
@end
@interface OldClass : NSObject
- (void)member API_AVAILABLE(macos(27.0));
@end
API_AVAILABLE_BEGIN(macos(16.0))
extern int RegionConstant;
API_AVAILABLE_END
typedef enum { kEnumValue = 1 } EnumType;
void LegacyMacro(void) NS_AVAILABLE_MAC(10_9);
void StartingMacro(void) __OSX_AVAILABLE_STARTING(__MAC_14_2, __IPHONE_NA);
"""


class HeaderAvailability(unittest.TestCase):
    NAMES = {"kOldKey", "kNewKey", "kCommentOnly", "OldFunction", "NewFunction", "PlainFunction", "NewClass", "OldClass", "RegionConstant", "kEnumValue", "LegacyMacro", "StartingMacro"}

    def setUp(self):
        self.found = audit.scan_header(HEADER, self.NAMES)

    def test_versions_come_from_the_declaration(self):
        self.assertEqual(self.found["kOldKey"], "10.12")
        self.assertEqual(self.found["kNewKey"], "26.0")
        self.assertEqual(self.found["OldFunction"], "11.0")
        self.assertEqual(self.found["NewFunction"], "15.4", "a declaration that spans lines")
        self.assertIsNone(self.found["PlainFunction"])
        self.assertEqual(self.found["LegacyMacro"], "10.9")
        self.assertEqual(self.found["StartingMacro"], "14.2")

    def test_classes_take_the_annotation_of_the_interface_not_of_their_members(self):
        self.assertEqual(self.found["@class:NewClass"], "26.0")
        self.assertIsNone(self.found["@class:OldClass"])

    def test_comments_enum_values_and_regions(self):
        self.assertNotIn("kCommentOnly", self.found)
        self.assertNotIn("kEnumValue", self.found)
        self.assertEqual(self.found["RegionConstant"], "16.0")

    def test_symbol_names(self):
        self.assertEqual(audit.symbol_identifier("_kNewKey"), ("c", "kNewKey"))
        self.assertEqual(audit.symbol_identifier("_OBJC_CLASS_$_NewClass"), ("class", "NewClass"))
        self.assertIsNone(audit.symbol_identifier("_$s7SwiftUI4ViewMp"))
        self.assertIsNone(audit.symbol_identifier("__ZNSt3__16vectorIiE"))

    def test_classification_flags_only_strong_imports_above_the_claim(self):
        index = {"kNewKey": "26.0", "kOldKey": "10.12", "NewFunction": "15.4", "PlainFunction": None, "@class:NewClass": "26.0"}
        imports = [("_kNewKey", "CoreFoundation", False), ("_kOldKey", "CoreFoundation", False), ("_NewFunction", "libSystem", True),
                   ("_PlainFunction", "libSystem", False), ("_OBJC_CLASS_$_NewClass", "Foundation", False), ("_$s7SwiftUI4ViewMp", "SwiftUI", False),
                   ("_av_foo", "libavcodec.63", False), ("_unknown_symbol", "libSystem", False)]
        result = audit.classify_imports(imports, index, "15.0", {"CoreFoundation", "libSystem", "Foundation", "SwiftUI"})
        self.assertEqual(sorted(v["symbol"] for v in result["violations"]), ["_OBJC_CLASS_$_NewClass", "_kNewKey"])
        self.assertEqual([v["symbol"] for v in result["weakNewer"]], ["_NewFunction"])
        self.assertEqual((result["older"], result["unannotated"], result["notInHeaders"], result["swiftOrCxx"], result["fromBundledLibraries"]), (1, 1, 1, 1, 1))
        relaxed = audit.classify_imports(imports, index, "26.0", {"CoreFoundation", "libSystem", "Foundation", "SwiftUI"})
        self.assertEqual(relaxed["violations"], [])

    def test_a_mention_in_an_older_declaration_does_not_hide_the_introduction(self):
        declaring = "extern const CFStringRef kSharedName API_AVAILABLE(macos(26.0));\n"
        mention = "void UseIt(CFStringRef kSharedName) API_AVAILABLE(macos(10.15));\n"
        merged = audit.scan_header_sightings(declaring, {"kSharedName"})
        merged["kSharedName"] += audit.scan_header_sightings(mention, {"kSharedName"})["kSharedName"]
        self.assertEqual(audit.reduce_sightings(merged["kSharedName"]), ("26.0", False), "the declaration wins over the mention")
        self.assertEqual(audit.reduce_sightings([("10.15", True), ("26.0", True)]), ("26.0", True), "disagreeing declarations: latest, flagged")
        self.assertEqual(audit.reduce_sightings([("10.15", False), ("26.0", False)]), ("10.15", False), "only mentions: earliest")
        members = audit.scan_header_sightings("@interface Evt : NSObject\n@property (nonatomic) double time API_AVAILABLE(macos(26.0));\n@end\nvoid Run(double time) API_AVAILABLE(macos(26.0));\n", {"time"})
        self.assertEqual([d for _v, d in members["time"]], [False, False], "a property and a parameter are not declarations of a C symbol")
        categories = audit.scan_header_sightings("@interface Cls (Extra) API_AVAILABLE(macos(26.0))\n@end\n@interface Cls : NSObject\n@end\n", {"Cls"})
        self.assertEqual(audit.reduce_sightings(categories["@class:Cls"]), (None, False), "a newer category does not make the class newer")
        self.assertEqual(audit.reduce_sightings([(None, True)]), (None, False))

    def test_sources_headings_must_run_in_order(self):
        self.assertIsNone(sources.heading_problem("## 1. A\n\n## 2. B\n## 3. C\n"))
        self.assertIsNotNone(sources.heading_problem("## 1. A\n## 2. B\n## 5. C\n## 5. D\n"))
        self.assertIsNotNone(sources.heading_problem("## 1. A\n## 3. C\n## 2. B\n"))
        self.assertIsNone(sources.heading_problem((SCRIPTS.parent / "docs" / "SOURCES.md").read_text(encoding="utf-8")))

    def test_headers_and_pkgconfig_files_are_covered_by_the_prefix_digest(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            keg = root / "Cellar" / "zlib" / "1.0"
            (keg / "include").mkdir(parents=True)
            (keg / "lib" / "pkgconfig").mkdir(parents=True)
            (keg / "include" / "z.h").write_text("#define V 1\n")
            (keg / "lib" / "pkgconfig" / "z.pc").write_text("Version: 1\n")
            (keg / "lib" / "libz.dylib").write_bytes(b"\xcf\xfa\xed\xfe")
            macho = {"Cellar/zlib/1.0/lib/libz.dylib"}
            first, count = fetch.other_files_digest(root, macho)
            self.assertEqual(count, 2, "the Mach-O file is hashed by the manifest, not here")
            (keg / "lib" / "libz.dylib").write_bytes(b"changed")
            self.assertEqual(fetch.other_files_digest(root, macho)[0], first)
            (keg / "include" / "z.h").write_text("#define V 2\n")
            self.assertNotEqual(fetch.other_files_digest(root, macho)[0], first, "a changed header is detected")
            (keg / "include" / "z.h").write_text("#define V 1\n")
            (keg / "lib" / "pkgconfig" / "z.pc").write_text("Version: 2\n")
            self.assertNotEqual(fetch.other_files_digest(root, macho)[0], first, "a changed .pc file is detected")

    def test_dyld_import_lines(self):
        text = "x [arm64]:\n    -imports:\n      0x0000  _$sytWV  (from libswiftCore)\n      0x0070  _pipe2 [weak-import] (from libSystem)\n"
        self.assertEqual(audit.parse_dyld_imports(text), [("_$sytWV", "libswiftCore", False), ("_pipe2", "libSystem", True)])
        self.assertEqual(audit.system_short_name("/usr/lib/libSystem.B.dylib"), "libSystem")
        self.assertEqual(audit.system_short_name("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"), "AppKit")
        self.assertIsNone(audit.system_short_name("@rpath/libmpv.2.dylib"))


RECORD = SCRIPTS.parent / "third_party" / "homebrew-formulae.json"


def source_built_record(**over):
    entry = {"version": "9.0.2_flayer1", "upstreamVersion": "9.0.2", "kind": "source", "licenceClass": "GPL", "source": "https://example.org/ffmpeg-9.0.2.tar.xz",
             "sourceSHA256": "a" * 64, "sourceBytes": 12, "buildPrefix": "/opt/flayer-ffmpeg-build", "recipeBasis": {"formula": "ffmpeg", "tapRevision": "b" * 40},
             "configure": ["--prefix=/opt/flayer-ffmpeg-build", "--enable-gpl", "--enable-libmysofa"], "linkedBottles": ["foo"], "requiredFilters": ["sofalizer"],
             "embedded": [{"name": "libmysofa", "version": "1.3.5", "licence": "BSD-3-Clause", "source": "https://example.org/m.tar.gz", "sourceSHA256": "c" * 64,
                           "sourceCommit": "d" * 40, "linking": "static"}]}
    entry.update(over)
    return {"formulae": {"foo": {"version": "1.0"}}, "sourceBuilt": {"ffmpeg": entry}}


class SourceBuiltRecord(unittest.TestCase):
    def test_the_real_record_moves_ffmpeg_out_of_the_bottles(self):
        import json
        record = json.loads(RECORD.read_text(encoding="utf-8"))
        self.assertNotIn("ffmpeg", record["formulae"])
        self.assertIn("ffmpeg", record["sourceBuilt"])
        self.assertEqual(fetch.validate_record(record, "arm64_sequoia"), [])
        self.assertEqual(fetch.validate_source_built(record), [])
        self.assertNotIn("--enable-nonfree", record["sourceBuilt"]["ffmpeg"]["configure"])
        self.assertIn("--enable-libmysofa", record["sourceBuilt"]["ffmpeg"]["configure"])

    def test_a_valid_entry_and_each_kind_of_defect(self):
        self.assertEqual(fetch.validate_source_built(source_built_record()), [])
        self.assertEqual(fetch.validate_source_built({"formulae": {}}), [], "a record without source-built components is fine")
        defects = [source_built_record(kind="bottle"), source_built_record(version="9.0.2"), source_built_record(source="http://example.org/x.tar.xz"),
                   source_built_record(sourceSHA256="abc"), source_built_record(sourceBytes=0), source_built_record(buildPrefix="/tmp/x"),
                   source_built_record(buildPrefix="/opt/x/"), source_built_record(configure=["--enable-gpl"]),
                   source_built_record(configure=["--prefix=/opt/flayer-ffmpeg-build", "--enable-nonfree"]), source_built_record(recipeBasis={}),
                   source_built_record(linkedBottles=["nothere"]), source_built_record(requiredFilters=[]), source_built_record(requiredFilters=["volume"]),
                   source_built_record(embedded=[{"name": "m", "licence": "x", "linking": "y", "source": "https://e/x", "sourceSHA256": "c" * 64, "sourceCommit": "short"}]),
                   source_built_record(embedded=[{"name": "m", "source": "https://e/x", "sourceSHA256": "c" * 64, "sourceCommit": "d" * 40}])]
        for record in defects:
            self.assertTrue(fetch.validate_source_built(record), record["sourceBuilt"]["ffmpeg"])
        both = source_built_record()
        both["formulae"]["ffmpeg"] = {"version": "1"}
        self.assertTrue(fetch.validate_source_built(both), "a component is either a bottle or built from source")

    def test_pending_components_leave_the_roots_of_stage_one(self):
        roots = ["opt/ffmpeg/bin/ffmpeg", "opt/ffmpeg/lib/libavcodec.63.dylib", "opt/libass/lib/libass.9.dylib"]
        self.assertEqual(fetch.active_roots(roots, ["ffmpeg"]), ["opt/libass/lib/libass.9.dylib"])
        self.assertEqual(fetch.active_roots(roots, []), roots)


class SourceBuiltRelocation(unittest.TestCase):
    NEUTRAL = "/opt/flayer-ffmpeg-build"
    KEG = PREFIX + "/Cellar/ffmpeg/9.0.2_flayer1"
    OTOOL = """libavfilter.12.dylib:
Load command 0
          cmd LC_ID_DYLIB
     name /opt/flayer-ffmpeg-build/lib/libavfilter.12.dylib (offset 24)
Load command 1
          cmd LC_BUILD_VERSION
      platform 1
         minos 15.0
Load command 2
          cmd LC_LOAD_DYLIB
         name /opt/flayer-ffmpeg-build/lib/libavutil.61.dylib (offset 24)
Load command 3
          cmd LC_LOAD_DYLIB
         name %(p)s/opt/libvmaf/lib/libvmaf.3.dylib (offset 24)
Load command 4
          cmd LC_LOAD_DYLIB
         name /usr/lib/libz.1.dylib (offset 24)
"""

    def test_neutral_prefix_becomes_the_keg_then_the_opt_form(self):
        info = audit.parse_load_commands(self.OTOOL % {"p": PREFIX})
        plan = fetch.plan_relocation(info, PREFIX, self.KEG + "/lib/libavfilter.12.dylib", source_built={self.NEUTRAL: self.KEG})
        self.assertEqual(plan["id"], PREFIX + "/opt/ffmpeg/lib/libavfilter.12.dylib")
        self.assertEqual(plan["changes"], [(self.NEUTRAL + "/lib/libavutil.61.dylib", PREFIX + "/opt/ffmpeg/lib/libavutil.61.dylib")],
                         "the reference into the prefix and the system library stay as they are")

    def test_without_the_mapping_a_neutral_reference_is_refused(self):
        info = audit.parse_load_commands(self.OTOOL % {"p": PREFIX})
        with self.assertRaises(fetch.Failure):
            fetch.plan_relocation(info, PREFIX, self.KEG + "/lib/libavfilter.12.dylib")

    def test_a_similar_looking_folder_is_not_the_neutral_prefix(self):
        with self.assertRaises(fetch.Failure):
            fetch.rewrite_reference("/opt/flayer-ffmpeg-build-other/lib/x.dylib", PREFIX, "f", [], lambda p: True, source_built={self.NEUTRAL: self.KEG})


class SourceBuiltManifest(unittest.TestCase):
    def build(self, **over):
        entry = source_built_record()["sourceBuilt"]["ffmpeg"]
        build = {"version": entry["version"], "upstreamVersion": "9.0.2", "sourceURL": entry["source"], "sourceSHA256": entry["sourceSHA256"], "sourceBytes": 12,
                 "buildPrefix": entry["buildPrefix"], "configureArguments": entry["configure"], "prefixManifestSHA256": "f" * 64, "deploymentTarget": "15.0",
                 "embedded": [{"name": "libmysofa", "version": "1.3.5", "sourceSHA256": "c" * 64, "sourceCommit": "d" * 40}], "files": {"bin/ffmpeg": {"sha256": "1" * 64}}, "comparisonWithBaseline": {"baselinePrefix": "x", "problems": []}}
        build.update(over)
        return build, entry

    def test_a_matching_manifest_passes(self):
        build, entry = self.build()
        self.assertEqual(fetch.check_source_built_manifest(build, entry, "f" * 64, "15.0"), [])

    def test_each_mismatch_is_reported(self):
        for over in [{"version": "9.0.2_other"}, {"sourceSHA256": "0" * 64}, {"configureArguments": ["--enable-gpl"]}, {"buildPrefix": "/opt/other"}, {"prefixManifestSHA256": "0" * 64},
                     {"deploymentTarget": "26.0"}, {"deploymentTarget": ""}, {"files": {}},
                     {"embedded": [{"name": "libmysofa", "version": "1.3.6", "sourceSHA256": "c" * 64, "sourceCommit": "d" * 40}]},
                     {"configureArguments": ["--prefix=/opt/flayer-ffmpeg-build", "--enable-gpl", "--enable-libmysofa", "--enable-nonfree"]},
                     {"comparisonWithBaseline": None}, {"comparisonWithBaseline": {"problems": ["filters: volume removed"]}}, {"comparisonWithBaseline": {"baselinePrefix": "x"}}]:
            build, entry = self.build(**over)
            self.assertTrue(fetch.check_source_built_manifest(build, entry, "f" * 64, "15.0"), over)

    def test_a_build_without_a_baseline_comparison_is_refused(self):
        build, entry = self.build()
        del build["comparisonWithBaseline"]
        problems = fetch.check_source_built_manifest(build, entry, "f" * 64, "15.0")
        self.assertEqual(len(problems), 1)
        self.assertIn("baseline", problems[0])

    def test_keg_inventory_detects_missing_added_and_changed_files(self):
        with tempfile.TemporaryDirectory() as folder:
            keg = pathlib.Path(folder)
            (keg / "lib").mkdir()
            (keg / ".flayer").mkdir()
            (keg / "lib" / "libx.1.0.dylib").write_bytes(b"one")
            (keg / "lib" / "libx.1.dylib").symlink_to("libx.1.0.dylib")
            (keg / ".flayer" / "build-manifest.json").write_text("{}")
            listed = fetch.keg_inventory(keg, skip={".flayer/build-manifest.json"})
            self.assertEqual(sorted(listed), ["lib/libx.1.0.dylib", "lib/libx.1.dylib"])
            self.assertEqual(listed["lib/libx.1.dylib"], {"symlink": "libx.1.0.dylib"})
            self.assertEqual(fetch.check_keg_inventory(fetch.keg_inventory(keg, skip={".flayer/build-manifest.json"}), listed), [])
            (keg / "lib" / "libx.1.0.dylib").write_bytes(b"two")
            (keg / "extra.txt").write_text("x")
            (keg / "lib" / "libx.1.dylib").unlink()
            problems = fetch.check_keg_inventory(fetch.keg_inventory(keg, skip={".flayer/build-manifest.json"}), listed)
            self.assertEqual(sorted(p.split(":")[0] for p in problems), ["changed after the build", "missing", "not in the build manifest"])


class StageTwoRollback(unittest.TestCase):
    def test_the_first_stage_prefix_is_restored(self):
        with tempfile.TemporaryDirectory() as folder:
            prefix = pathlib.Path(folder).resolve()
            (prefix / "Cellar" / "ffmpeg" / "9.0.2_flayer1").mkdir(parents=True)
            (prefix / "opt").mkdir()
            (prefix / "opt" / "ffmpeg").symlink_to("../Cellar/ffmpeg/9.0.2_flayer1")
            manifest = prefix / "runtime-manifest.json"
            manifest.write_text('{"completed": true}')
            fetch.roll_back_stage_two(prefix, ["ffmpeg"], manifest, b'{"pendingSourceBuilt": ["ffmpeg"]}')
            self.assertFalse((prefix / "Cellar" / "ffmpeg").exists())
            self.assertFalse((prefix / "opt" / "ffmpeg").is_symlink())
            self.assertEqual(manifest.read_text(), '{"pendingSourceBuilt": ["ffmpeg"]}')


class FilterCheck(unittest.TestCase):
    LISTING = " TS  sofalizer        N->N       SOFAlizer\n T.  volume           A->A       Change input volume.\n"

    def test_the_required_list_cannot_be_emptied_by_a_record(self):
        records = fetch.release_records
        self.assertEqual(records.required_filters({"requiredFilters": []}), ["sofalizer"])
        self.assertEqual(records.required_filters({}), ["sofalizer"])
        self.assertEqual(records.required_filters({"requiredFilters": ["volume"]}), ["sofalizer", "volume"])

    def test_filters_are_measured_in_the_output(self):
        records = fetch.release_records
        self.assertEqual(records.missing_filters(self.LISTING, ["sofalizer"]), [])
        self.assertTrue(records.missing_filters(self.LISTING, ["sofalizer", "nothere"]))
        self.assertTrue(records.missing_filters("garbage", ["sofalizer"]), "an output without a filter list is a problem")


class PendingPrefix(unittest.TestCase):
    def prefix_with_manifest(self, folder, **extra):
        import hashlib
        import json
        prefix = pathlib.Path(folder).resolve()
        manifest = {"prefix": str(prefix), "formulae": {}, "otherFilesSHA256": hashlib.sha256().hexdigest()}
        manifest.update(extra)
        (prefix / "runtime-manifest.json").write_text(json.dumps(manifest))
        return prefix

    def test_a_prefix_that_waits_for_stage_two_is_refused_unless_allowed(self):
        with tempfile.TemporaryDirectory() as folder:
            prefix = self.prefix_with_manifest(folder, pendingSourceBuilt=["ffmpeg"])
            with self.assertRaises(fetch.Failure) as caught:
                fetch.verify(prefix, "15.0")
            self.assertIn("ffmpeg", str(caught.exception))
            self.assertEqual(fetch.verify(prefix, "15.0", allow_pending=True)["pendingSourceBuilt"], ["ffmpeg"])

    def test_a_complete_prefix_verifies(self):
        with tempfile.TemporaryDirectory() as folder:
            prefix = self.prefix_with_manifest(folder)
            self.assertIn("formulae", fetch.verify(prefix, "15.0"))

    def test_stage_two_refuses_a_prefix_without_pending_components(self):
        import argparse
        with tempfile.TemporaryDirectory() as folder:
            prefix = self.prefix_with_manifest(folder)
            args = argparse.Namespace(complete=prefix, max_minimum="15.0", source_built=["ffmpeg=" + folder], record=RECORD, tag="arm64_sequoia", self_check=False)
            with self.assertRaises(fetch.Failure) as caught:
                fetch.complete(args)
            self.assertIn("no pending", str(caught.exception))

    def test_stage_two_needs_exactly_the_pending_components(self):
        import argparse
        with tempfile.TemporaryDirectory() as folder:
            prefix = self.prefix_with_manifest(folder, pendingSourceBuilt=["ffmpeg"])
            for given in ([], ["other=" + folder], ["ffmpeg"], ["ffmpeg=" + folder, "ffmpeg=" + folder]):
                args = argparse.Namespace(complete=prefix, max_minimum="15.0", source_built=given, record=RECORD, tag="arm64_sequoia", self_check=False)
                with self.assertRaises(fetch.Failure, msg=given):
                    fetch.complete(args)


if __name__ == "__main__":
    unittest.main()
