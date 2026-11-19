#!/usr/bin/env python3
"""effect-lab: score mpv GLSL shader chains against ground truth and time them.

Standard library only; calls ffmpeg/ffprobe from PATH and the Flayer command line binary
(`<flayer> backend shade ...`, which renders offscreen and needs no window).

  effect-lab.py upscale --refs DIR --chains chains.json --factor 2 --flayer BIN --work DIR --report out.md [--json out.json]
  effect-lab.py chroma  --refs DIR --chains chains.json --flayer BIN --work DIR --report out.md [--json out.json]
  effect-lab.py native  --refs DIR --chains chains.json --degrade none|noise:S|bitrate:CRF|banding:N --flayer BIN --work DIR --report out.md
  effect-lab.py edge    --chains chains.json --factor 2 --flayer BIN --work DIR --report out.md [--json out.json]
  effect-lab.py timing  --video FILE --chains chains.json --sizes 1920x1080,3840x2160 --frames 60 --repeat 3 --hwdec no|auto --flayer BIN --report out.md

chains.json is a list (or {"chains": [...]}) of
  {"id": "ravu", "name": "RAVU Lite R3", "shaders": ["ravuLiteR3"], "options": {"scale": "lanczos"}}
`shaders` are bundled shader ids or absolute .glsl paths, in order; `options` are the mpv options
`backend shade --option` allows. A chain that does not set `scale` is run with scale=lanczos (pinned, so that
no row silently uses mpv's default scaler). The baseline of every mode is a plain Lanczos chain without
shaders (upscale, timing) or the "no processing" row (native, edge); chroma uses the chain marked "baseline".
Every report has an `engaged` column: the chain's output picture compared pixel by pixel with the picture rendered with the
same options and no shaders (a chain whose picture is identical did not engage, and a loud warning is printed); the number of
GLSL programs it added (passesCompiled) is shown as extra information. Every report also states the dither setting and, for the
4:2:0 test inputs, the chroma siting.
  effect-lab.py selfcheck --work DIR   verifies the input tags, the chroma siting and the noise path of this script (needs only ffmpeg)
"""
import argparse
import datetime
import json
import math
import os
import random
import re
import shutil
import statistics
import subprocess
import sys
import zlib
from fractions import Fraction

IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".bmp", ".tif", ".tiff", ".webp"}
INF_DB = 100.0  # identical images give an infinite PSNR; cap it so means stay finite

# --- exact filter strings (quoted verbatim in the reports) -------------------------------------------
SRGB_TO_LINEAR = ("lutrgb=r='if(lte(val/maxval,0.04045),val/12.92,maxval*pow((val/maxval+0.055)/1.055,2.4))':"
                  "g='if(lte(val/maxval,0.04045),val/12.92,maxval*pow((val/maxval+0.055)/1.055,2.4))':"
                  "b='if(lte(val/maxval,0.04045),val/12.92,maxval*pow((val/maxval+0.055)/1.055,2.4))'")
LINEAR_TO_SRGB = ("lutrgb=r='if(lte(val/maxval,0.0031308),val*12.92,maxval*(1.055*pow(val/maxval,1/2.4)-0.055))':"
                  "g='if(lte(val/maxval,0.0031308),val*12.92,maxval*(1.055*pow(val/maxval,1/2.4)-0.055))':"
                  "b='if(lte(val/maxval,0.0031308),val*12.92,maxval*(1.055*pow(val/maxval,1/2.4)-0.055))'")
# The 4:2:0 test inputs are left-sited (MPEG-2 style, what most H.264 video uses): the chroma samples are placed with swscale's
# out_h_chr_pos=0 / out_v_chr_pos=128 and the stream is tagged `left`. (swscale's default places them at the centre while ffmpeg
# tags H.264 as left: measured on Kodak, the tag-matched decode was 0.5 to 2 dB better in chroma, see `selfcheck`.)
CHROMA_SITING = "left"
CHROMA_SITING_TEXT = "left (MPEG-2 style): data placed with swscale out_h_chr_pos=0, out_v_chr_pos=128 and the stream tagged chroma_sample_location=left"
TO_YUV420_FILTER = ("scale=in_range=pc:out_range=tv:out_color_matrix=bt709:out_h_chr_pos=0:out_v_chr_pos=128:"
                    "flags=bicubic+accurate_rnd+full_chroma_int,format=yuv420p")
# `-color_trc` / `-color_primaries` given as output options are not written when the frames carry no tags of their own
# (the stream then reads back as unknown); setparams puts them on the frames, which the encoder does write.
SET_PARAMS = "setparams=colorspace=bt709:color_primaries=bt709:color_trc=iec61966-2-1:range=tv"
EXPECTED_TAGS = {"color_space": "bt709", "color_transfer": "iec61966-2-1", "color_primaries": "bt709", "color_range": "tv",
                 "chroma_location": CHROMA_SITING}
# The source frames are sRGB images, so the stream carries the sRGB transfer (ffprobe: iec61966-2-1) with BT.709 matrix and primaries.
VIDEO_TAGS = ["-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "iec61966-2-1", "-color_range", "tv",
              "-chroma_sample_location", CHROMA_SITING]
X264_ARGS = ["-c:v", "libx264", "-qp", "0", "-preset", "veryslow", "-pix_fmt", "yuv420p"]
TO_YUV444_FULL = "scale=out_color_matrix=bt709:out_range=pc:flags=accurate_rnd+full_chroma_int,format=yuv444p"


def downscale_filter(low_width, low_height):
    """Linear-light downscale of an sRGB image to low_width x low_height (16-bit intermediate)."""
    return (f"format=rgb48le,{SRGB_TO_LINEAR},scale={low_width}:{low_height}:flags=bicubic+accurate_rnd+full_chroma_int,"
            f"{LINEAR_TO_SRGB},format=rgb24")


def read_tags(path):
    """The colour tags the stream actually carries, as a dict (read back from the file, never assumed)."""
    out = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
               "stream=pix_fmt,color_space,color_transfer,color_primaries,color_range,chroma_location", "-of", "default=nw=1", path]).stdout
    return dict(line.split("=", 1) for line in out.strip().splitlines() if "=" in line)


def probe_tags(path):
    values = read_tags(path)
    return (f"pix_fmt {values.get('pix_fmt')}, matrix {values.get('color_space')}, transfer {values.get('color_transfer')}, "
            f"primaries {values.get('color_primaries')}, range {values.get('color_range')}, chroma siting {values.get('chroma_location')}")


def verify_tags(path):
    """Fails loudly when a written 4:2:0 input does not carry exactly the tags the data was made for."""
    values = read_tags(path)
    wrong = {key: values.get(key) for key, expected in EXPECTED_TAGS.items() if values.get(key) != expected}
    if wrong:
        raise LabError(f"{os.path.basename(path)} does not carry the intended tags: read back {wrong}, expected "
                       f"{ {key: EXPECTED_TAGS[key] for key in wrong} }")


class LabError(Exception):
    pass


def run(cmd, cwd=None, check=True):
    result = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and result.returncode != 0:
        raise LabError(f"{os.path.basename(cmd[0])} failed ({result.returncode}): {' '.join(cmd[1:6])} ...\n{result.stderr.strip()[-800:]}")
    return result


def ffmpeg(args, cwd=None):
    return run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"] + args, cwd=cwd)


def image_size(path):
    out = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", path]).stdout
    width, height = out.strip().split(",")[:2]
    return int(width), int(height)


def video_fps(path):
    out = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate", "-of", "csv=p=0", path]).stdout.strip()
    numerator, _, denominator = out.partition("/")
    return float(numerator) / float(denominator or 1)


def machine_info():
    """Mac model identifier and GPU name only."""
    model = run(["sysctl", "-n", "hw.model"], check=False).stdout.strip() or "unknown"
    gpu = "unknown"
    try:
        data = json.loads(run(["system_profiler", "SPDisplaysDataType", "-json"], check=False).stdout)
        gpu = ", ".join(item.get("sppci_model", "?") for item in data.get("SPDisplaysDataType", [])) or "unknown"
    except (ValueError, KeyError):
        pass
    return {"model": model, "gpu": gpu}


def ffmpeg_version():
    return run(["ffmpeg", "-version"]).stdout.splitlines()[0]


def vmaf_backend():
    """Returns ('ffmpeg', None), ('cli', path) or (None, reason)."""
    if re.search(r"\blibvmaf\b", run(["ffmpeg", "-hide_banner", "-filters"]).stdout):
        return "ffmpeg", None
    cli = shutil.which("vmaf")
    if cli:
        return "cli", cli
    return None, "this ffmpeg build has no libvmaf filter and no `vmaf` command line tool was found"


def load_chains(path):
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    chains = data["chains"] if isinstance(data, dict) else data
    seen = set()
    for chain in chains:
        if "id" not in chain:
            raise LabError("every chain needs an id")
        if chain["id"] in seen:
            raise LabError(f"duplicate chain id {chain['id']}")
        seen.add(chain["id"])
        chain.setdefault("name", chain["id"])
        chain.setdefault("shaders", [])
        chain.setdefault("options", {})
        chain["options"] = dict(chain["options"])
        if "scale" not in chain["options"]:
            chain["options"] = {"scale": "lanczos", **chain["options"]}    # pinned: never mpv's default scaler
    if sum(1 for chain in chains if chain.get("baseline")) > 1:
        raise LabError("more than one chain is marked baseline")
    return chains


def plain_chain(chain):
    return not chain["shaders"] and chain["options"] == {"scale": "lanczos"}


def with_baseline(chains, chain_id, name):
    """Makes the plain Lanczos chain (no shaders) the only baseline, adding it at the front when missing."""
    chains = [dict(chain) for chain in chains]
    existing = next((chain for chain in chains if plain_chain(chain)), None)
    if existing is None:
        used = {chain["id"] for chain in chains}
        existing = {"id": chain_id if chain_id not in used else chain_id + "-baseline", "name": name, "shaders": [], "options": {"scale": "lanczos"}}
        chains.insert(0, existing)
    if any(chain.get("baseline") for chain in chains if chain is not existing):
        print(f"note: the baseline marked in the chains file is replaced by '{existing['name']}' (Lanczos, no shaders)", file=sys.stderr)
    for chain in chains:
        chain["baseline"] = chain is existing
    return chains


def with_no_processing(chains):
    """native and edge: the first row is always the plain pipeline, and it is the baseline."""
    chains = [dict(chain) for chain in chains if not plain_chain(chain)]
    chains.insert(0, {"id": "no-processing", "name": "no processing", "shaders": [], "options": {"scale": "lanczos"}, "baseline": True})
    for chain in chains[1:]:
        chain["baseline"] = False
    return chains


def list_refs(directory):
    refs = sorted(name for name in os.listdir(directory) if os.path.splitext(name)[1].lower() in IMAGE_EXTENSIONS)
    if not refs:
        raise LabError(f"no reference images in {directory}")
    return [os.path.join(directory, name) for name in refs]


def shade(flayer, input_path, size, chain=None, frames=1, seek=None, out=None, timeout=600, hwdec=None):
    """Runs `backend shade`; returns (json_or_None, error_text_or_None)."""
    cmd = [flayer, "backend", "shade", "--input", input_path, "--size", f"{size[0]}x{size[1]}", "--frames", str(frames)]
    for shader in (chain or {}).get("shaders", []):
        cmd += ["--shader", shader]
    for key, value in (chain or {}).get("options", {}).items():
        cmd += ["--option", f"{key}={value}"]
    if seek is not None:
        cmd += ["--seek", str(seek)]
    if out:
        cmd += ["--out", out]
    if hwdec:
        cmd += ["--hwdec", hwdec]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, f"timed out after {timeout}s"
    parsed = None
    try:
        parsed = json.loads(result.stdout) if result.stdout.strip() else None
    except ValueError:
        pass
    if result.returncode != 0:
        reason = result.stderr.strip().splitlines()[-1] if result.stderr.strip() else f"exit status {result.returncode}"
        return parsed, reason
    return parsed, None


# --- engagement ----------------------------------------------------------------------------------------
def picture_difference(first, second, directory, tag):
    """(mse, psnr) over all RGB samples of two equally sized pictures; mse 0 means identical pixels. None when it cannot be measured."""
    stats = os.path.join(directory, f"engaged-{tag}.txt")
    try:
        ffmpeg(["-i", first, "-i", second, "-filter_complex",
                f"[0:v]format=rgb24[a];[1:v]format=rgb24[b];[a][b]psnr=stats_file={os.path.basename(stats)}", "-f", "null", "-"], cwd=directory)
        values = parse_stats(stats)
    except (LabError, OSError):
        return None, None
    return values.get("mse_avg"), values.get("psnr_avg")


class Engagement:
    """Did the shaders change the picture? The chain's output is compared pixel by pixel with the picture rendered with the same
    options and no shaders (rendered here, never assumed). The number of GLSL programs the chain added (passesCompiled over the same
    options without shaders) is kept as extra information: a program can be served from mpv's compile cache, and a pass can run
    without changing a pixel, so the count alone does not say whether the picture changed."""

    def __init__(self, flayer, hwdec=None, work=None):
        self.flayer, self.hwdec, self.work = flayer, hwdec, work or os.getcwd()
        self.cache, self.warnings, self.counter = {}, [], 0
        os.makedirs(self.scratch, exist_ok=True)

    @property
    def scratch(self):
        return os.path.join(self.work, "_engagement")

    def discard(self):
        """Removes the scratch folder; the timing mode has no work directory of its own and must not leave one next to the report."""
        shutil.rmtree(self.scratch, ignore_errors=True)

    def baseline(self, input_path, size, options, seek=None):
        """(passes compiled, picture path) of the same options without shaders, or None when it could not be rendered."""
        key = (input_path, size, tuple(sorted(options.items())), seek)
        if key not in self.cache:
            self.counter += 1
            out = os.path.join(self.scratch, f"base-{self.counter}.png")
            if os.path.exists(out):
                os.remove(out)
            report, error = shade(self.flayer, input_path, size, {"shaders": [], "options": options}, frames=1, seek=seek, out=out, hwdec=self.hwdec)
            self.cache[key] = (report["passesCompiled"], out) if report and error is None and os.path.exists(out) else None
        return self.cache[key]

    def check(self, chain, input_path, size, passes, out=None, seek=None):
        """{"added": GLSL programs added or None, "mse", "psnr"} of the chain against the same options without shaders; None for a
        chain without shaders. `out` is the chain's picture when the caller already rendered it, else it is rendered here."""
        if not chain["shaders"]:
            return None
        base = self.baseline(input_path, size, chain["options"], seek)
        if base is None:
            return {"added": None, "mse": None, "psnr": None}
        if out is None or not os.path.exists(out):
            self.counter += 1
            out = os.path.join(self.scratch, f"chain-{self.counter}.png")
            report, error = shade(self.flayer, input_path, size, chain, frames=1, seek=seek, out=out, hwdec=self.hwdec)
            if report is None or error is not None or not os.path.exists(out):
                return {"added": None, "mse": None, "psnr": None}
            passes = report["passesCompiled"] if passes is None else passes
        self.counter += 1
        mse, psnr = picture_difference(out, base[1], self.scratch, str(self.counter))
        return {"added": None if passes is None else passes - base[0], "mse": mse, "psnr": psnr}


def engaged_text(items, shaders):
    """'-' for a chain without shaders; 'yes (PSNR vs the same options without shaders; programs added)', 'NO (...)', 'partial a/b' or '?'."""
    if not shaders:
        return "-"
    known = [item for item in items if item and item.get("mse") is not None]
    if not known:
        return "?"
    passes = [item["added"] for item in known if item.get("added") is not None]
    extra = f"{'+' if round(mean(passes)) >= 0 else ''}{round(mean(passes))} programs" if passes else "programs ?"
    engaged = [item for item in known if item["mse"] > 0]
    if not engaged:
        return f"NO (identical picture; {extra})"
    if len(engaged) < len(known):
        return f"partial {len(engaged)}/{len(known)} ({extra})"
    return f"yes ({mean([cap(item['psnr']) for item in engaged]):.1f} dB from none; {extra})"


def engagement_warnings(rows):
    """rows: (chain name, engaged text, where). Loud lines for every chain whose picture did not (fully) change."""
    lines = []
    for name, text, where in rows:
        if text.startswith("NO") or text.startswith("partial") or text == "?":
            lines.append(f"WARNING: chain '{name}' did not engage ({text}) {where}: its picture is the unfiltered baseline picture, not a shader result.")
    for line in lines:
        print("!!! " + line, file=sys.stderr)
    return lines


def warning_block(lines):
    return ["## WARNINGS", ""] + [f"- **{line}**" for line in lines] + [""] if lines else []


# --- image preparation -------------------------------------------------------------------------------
def encode_420(png, video, cwd):
    """Lossless yuv420p H.264 of one frame: BT.709 matrix and primaries, sRGB transfer, limited range, left chroma siting,
    all tags read back and checked."""
    ffmpeg(["-i", png, "-vf", TO_YUV420_FILTER + "," + SET_PARAMS, "-frames:v", "1"] + X264_ARGS + VIDEO_TAGS + [video], cwd=cwd)
    verify_tags(video)


def factor_fraction(factor):
    ratio = Fraction(str(factor)).limit_denominator(100)
    if ratio < 1:
        raise LabError("--factor must be at least 1")
    return ratio


def even_sizes(length, ratio):
    """Largest (low, high) <= length with low even, high = low * ratio an even integer."""
    low = int(length / ratio) // 2 * 2
    while low >= 2:
        high = low * ratio
        if high.denominator == 1 and high.numerator % 2 == 0 and high.numerator <= length:
            return low, int(high)
        low -= 2
    raise LabError("image too small for this factor")


def prepare_upscale_reference(ref, directory, factor):
    """Crops so that the low-resolution and the output size are both even integers (any rational factor)."""
    os.makedirs(directory, exist_ok=True)
    width, height = image_size(ref)
    ratio = factor_fraction(factor)
    (low_w, high_w), (low_h, high_h) = even_sizes(width, ratio), even_sizes(height, ratio)
    truth = os.path.join(directory, "truth.png")
    ffmpeg(["-i", ref, "-vf", f"crop={high_w}:{high_h}:0:0,format=rgb24", "-frames:v", "1", truth])
    low_rgb = os.path.join(directory, "low-rgb.png")
    ffmpeg(["-i", truth, "-vf", downscale_filter(low_w, low_h), "-frames:v", "1", low_rgb])
    low_video = os.path.join(directory, "low-420.mkv")
    encode_420(low_rgb, low_video, directory)
    return {"truth": truth, "low_rgb": low_rgb, "low_video": low_video, "size": (high_w, high_h), "low_size": (low_w, low_h)}


# --- metrics -----------------------------------------------------------------------------------------
def parse_stats(path):
    values = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            for key, value in re.findall(r"(\w+):(-?[\w.+-]+)", line):
                try:
                    values[key] = float(value)
                except ValueError:
                    pass
    return values


def cap(value):
    return INF_DB if value is None or math.isinf(value) or value > INF_DB else value


def plane_graph(plane):
    return f"{TO_YUV444_FULL},extractplanes={plane}"


def fidelity_metrics(distorted, truth, directory, want_chroma=False):
    """PSNR and SSIM of `distorted` against `truth` (both RGB images of equal size)."""
    tag = "m"
    # Both inputs are forced to rgb24 first: the renderer writes RGBA, and an alpha plane (MSE 0) averaged into
    # the RGB PSNR would inflate it by 10*log10(4/3) = 1.249 dB.
    parts = ["[0:v]format=rgb24,split=4[d1][d2][d3][d4]", "[1:v]format=rgb24,split=4[r1][r2][r3][r4]",
             f"[d1][r1]psnr=stats_file={tag}-psnr-rgb.txt[o1]", f"[d2][r2]ssim=stats_file={tag}-ssim-rgb.txt[o2]",
             f"[d3]{plane_graph('y')}[dy];[r3]{plane_graph('y')}[ry];[dy][ry]psnr=stats_file={tag}-psnr-y.txt[o3]",
             f"[d4]{plane_graph('y')}[dy2];[r4]{plane_graph('y')}[ry2];[dy2][ry2]ssim=stats_file={tag}-ssim-y.txt[o4]"]
    ffmpeg(["-i", distorted, "-i", truth, "-filter_complex", ";".join(parts),
            "-map", "[o1]", "-f", "null", "-", "-map", "[o2]", "-f", "null", "-",
            "-map", "[o3]", "-f", "null", "-", "-map", "[o4]", "-f", "null", "-"], cwd=directory)
    read = lambda name: parse_stats(os.path.join(directory, f"{tag}-{name}.txt"))
    metrics = {"psnr_rgb": cap(read("psnr-rgb").get("psnr_avg")), "ssim_rgb": read("ssim-rgb").get("All"),
               "psnr_y": cap(read("psnr-y").get("psnr_avg")), "ssim_y": read("ssim-y").get("All")}
    if want_chroma:
        parts = ["[0:v]format=rgb24,split=2[d1][d2]", "[1:v]format=rgb24,split=2[r1][r2]"]
        for index, plane in enumerate(("u", "v"), start=1):
            parts.append(f"[d{index}]{plane_graph(plane)}[d{plane}];[r{index}]{plane_graph(plane)}[r{plane}];"
                         f"[d{plane}][r{plane}]psnr=stats_file={tag}-psnr-{plane}.txt[o{index}]")
        ffmpeg(["-i", distorted, "-i", truth, "-filter_complex", ";".join(parts),
                "-map", "[o1]", "-f", "null", "-", "-map", "[o2]", "-f", "null", "-"], cwd=directory)
        metrics["psnr_u"] = cap(read("psnr-u").get("psnr_avg"))
        metrics["psnr_v"] = cap(read("psnr-v").get("psnr_avg"))
    return metrics


def vmaf_score(backend, distorted, truth, directory):
    kind, detail = backend
    if kind is None:
        return None
    convert = "format=rgb24,scale=out_color_matrix=bt709:out_range=tv:flags=accurate_rnd+full_chroma_int,format=yuv444p"
    log = os.path.join(directory, "vmaf.json")
    try:
        if kind == "ffmpeg":
            ffmpeg(["-i", distorted, "-i", truth, "-filter_complex",
                    f"[0:v]{convert}[d];[1:v]{convert}[r];[d][r]libvmaf=log_fmt=json:log_path=vmaf.json", "-f", "null", "-"], cwd=directory)
        else:
            for name, source in (("vmaf-d.y4m", distorted), ("vmaf-r.y4m", truth)):
                ffmpeg(["-i", source, "-vf", convert, "-frames:v", "1", name], cwd=directory)
            run([detail, "--reference", "vmaf-r.y4m", "--distorted", "vmaf-d.y4m", "--output", "vmaf.json", "--json"], cwd=directory)
        with open(log, encoding="utf-8") as handle:
            return json.load(handle)["pooled_metrics"]["vmaf"]["mean"]
    except (LabError, OSError, KeyError, ValueError):
        return None


# --- reports -----------------------------------------------------------------------------------------
def mean(values):
    values = [value for value in values if value is not None]
    return sum(values) / len(values) if values else None


def fmt(value, digits=2, signed=False):
    if value is None:
        return ""
    return f"{value:+.{digits}f}" if signed else f"{value:.{digits}f}"


def md_table(header, rows):
    lines = ["| " + " | ".join(header) + " |", "|" + "|".join("---" for _ in header) + "|"]
    lines += ["| " + " | ".join(str(cell) for cell in row) + " |" for row in rows]
    return "\n".join(lines)


def chain_label(chain):
    parts = list(chain["shaders"]) + [f"{key}={value}" for key, value in chain["options"].items()]
    return f"`{' '.join(parts) if parts else '(none)'}`"


def effective_dither(chain):
    """The dither the renderer uses for a chain: the harness default (`backend shade` pins dither=no) unless the chain sets it."""
    return chain["options"].get("dither", "no")


def dither_line(chains):
    values = {}
    for chain in chains or []:
        values.setdefault(effective_dither(chain), []).append(chain["id"])
    if len(values) <= 1:
        value = next(iter(values), "no")
        return (f"- Dither: `dither={value}` for every chain ({'the harness default; the player itself uses `fruit`' if value == 'no' else 'set by the chains'}); "
                "`dither-depth` stays auto, which is 8 on the 8-bit target")
    parts = "; ".join(f"`dither={value}`: {', '.join(ids)}" for value, ids in values.items())
    return f"- Dither: differs per chain ({parts}); the harness default is `no`, the player uses `fruit`"


def header_block(title, args, extra_lines, renderer_note=None, chains=None, siting=True):
    info = machine_info()
    lines = [f"# {title}", "",
             f"- Date: {datetime.date.today().isoformat()}",
             f"- Machine: {info['model']}, GPU {info['gpu']}",
             f"- ffmpeg: {ffmpeg_version()}",
             f"- Renderer: `{os.path.basename(args.flayer)} backend shade` (mpv OpenGL, offscreen, persistent render target, "
             f"{renderer_note or 'hwdec off'}, icc-profile-auto=no unless a chain overrides it)",
             dither_line(chains),
             "- Options: every chain shows its effective mpv options; a chain without an explicit `scale` is pinned to `scale=lanczos`"]
    if siting:
        lines.append(f"- 4:2:0 chroma siting of the test inputs: {CHROMA_SITING_TEXT}")
    return lines + extra_lines + [""]


MEANING = """## What these numbers do and do not mean

- PSNR, SSIM and VMAF measure fidelity to one specific ground-truth image. They reward output that is close to the
  original and punish everything else, including differences a viewer may prefer. They cannot rank sharpening, ringing
  control, deblocking, grain or any other effect whose aim is to look better rather than to match a reference: a chain
  that sharpens beyond the original will score worse here and may look better.
- The low-resolution inputs are synthetic (a known linear-light downscale of the reference). Real video has compression
  noise, different blur and different chroma siting, so a chain that wins here can lose on real content, and the reverse.
- Means are over the listed reference images only. Differences of a few hundredths of a dB or of 0.001 SSIM are not meaningful.
- VMAF is a model trained on specific viewing conditions and codec artefacts; treat it as a third opinion, not as ground truth.
- Timing is for this machine only. It measures the GPU cost of the render pass (offscreen, completion awaited with glFinish,
  no presentation to a display, no video decode and no read-back in the timed section), on the Apple silicon GPU named above.
  It does not predict other GPUs, thermal states, battery power, or the cost of decoding and presenting in the full player.
"""


def write_report(path, lines):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines).rstrip() + "\n")


def baseline_of(chains):
    return next((chain for chain in chains if chain.get("baseline")), None)


# --- shared scoring driver ----------------------------------------------------------------------------
def prepare_chroma_reference(ref, directory):
    os.makedirs(directory, exist_ok=True)
    width, height = image_size(ref)
    size = (width // 2 * 2, height // 2 * 2)
    truth = os.path.join(directory, "truth.png")
    ffmpeg(["-i", ref, "-vf", f"crop={size[0]}:{size[1]}:0:0,format=rgb24", "-frames:v", "1", truth])
    source = os.path.join(directory, "full-420.mkv")
    encode_420(truth, source, directory)
    return {"truth": truth, "low_video": source, "size": size}


def score_chains(args, chains, mode, prepare=None):
    """Shared driver of `upscale`, `chroma` and `native`: per-chain, per-reference results and engagement."""
    refs = list_refs(args.refs)
    if getattr(args, "limit", None):
        refs = refs[:args.limit]
    vmaf = (None, "VMAF is not computed for chroma scoring") if mode == "chroma" else vmaf_backend()
    engagement = Engagement(args.flayer, work=args.work)
    results = {chain["id"]: {"chain": chain, "per_ref": {}, "failures": [], "added": []} for chain in chains}
    prepared = {}
    for number, ref in enumerate(refs, start=1):
        name = os.path.splitext(os.path.basename(ref))[0]
        directory = os.path.join(args.work, name)
        print(f"[{number}/{len(refs)}] {name}", file=sys.stderr)
        if mode == "upscale":
            prep = prepare_upscale_reference(ref, directory, args.factor)
        elif mode == "chroma":
            prep = prepare_chroma_reference(ref, directory)
        else:
            prep = prepare(ref, directory)
        source, size = prep["low_video"], prep["size"]
        prepared[name] = prep
        for chain in chains:
            entry = results[chain["id"]]
            outputs = [("420", source)]
            if mode == "upscale" and args.also_rgb:
                outputs.append(("444", prep["low_rgb"]))
            for path_name, input_path in outputs:
                out = os.path.join(directory, f"{chain['id']}-{path_name}.png")
                if os.path.exists(out):
                    os.remove(out)
                report, error = shade(args.flayer, input_path, size, chain, frames=1, out=out)
                if error is not None or not os.path.exists(out):
                    entry["failures"].append(f"{name} ({path_name}): {error or 'no output'}")
                    continue
                try:
                    metrics = fidelity_metrics(out, prep["truth"], directory, want_chroma=(mode in ("chroma", "native")))
                    if mode in ("upscale", "native"):
                        metrics["vmaf"] = vmaf_score(vmaf, out, prep["truth"], directory)
                except LabError as exc:
                    entry["failures"].append(f"{name} ({path_name}): {exc}")
                    continue
                metrics["passes_compiled"] = report["passesCompiled"]
                metrics["still_image"] = report.get("stillImage")
                entry["per_ref"].setdefault(path_name, {})[name] = metrics
                if path_name == "420":
                    entry["added"].append(engagement.check(chain, input_path, size, report["passesCompiled"], out=out))
    return results, prepared, vmaf


def aggregate(entry, path_name, keys):
    per_ref = entry["per_ref"].get(path_name, {})
    return {key: mean([values.get(key) for values in per_ref.values()]) for key in keys}, len(per_ref)


def engagement_of(results, chains):
    texts = {chain["id"]: engaged_text(results[chain["id"]]["added"], chain["shaders"]) for chain in chains}
    warnings = engagement_warnings([(chain["name"], texts[chain["id"]], "on the 4:2:0 input") for chain in chains if chain["shaders"]])
    return texts, warnings


def failure_lines(chains, results):
    failures = [(chain["name"], item) for chain in chains for item in results[chain["id"]]["failures"]]
    return ["## Failures", ""] + [f"- {name}: {item}" for name, item in failures[:40]] + [""] if failures else []


def delta_cell(chain, base, data, ref, key, digits=2):
    if chain is base:
        return "baseline"
    return fmt(None if not base or data.get(key) is None or ref.get(key) is None else data[key] - ref[key], digits, True)


def dump_json(args, payload):
    payload.setdefault("chroma_siting", CHROMA_SITING)
    if isinstance(payload.get("options"), dict):
        payload.setdefault("dither", {key: value.get("dither", "no") for key, value in payload["options"].items()})
    if args.json:
        with open(args.json, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=1)


def time_chain_still(args, chain, prep):
    """Separate timing run: the chain re-rendered 20 times on the first reference's input."""
    report, error = shade(args.flayer, prep["low_video"], prep["size"], chain, frames=20)
    if error is not None or report is None or report.get("renderMillisecondsMedian") is None:
        return None
    return report["renderMillisecondsMedian"]


# --- selfcheck ---------------------------------------------------------------------------------------
def raw_yuv420(path):
    result = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
    if result.returncode != 0:
        raise LabError("could not read samples of " + path)
    return result.stdout


def command_selfcheck(args):
    """Checks that the 4:2:0 test inputs are what the reports say they are. Returns 0 when every check passes."""
    ref = args.ref
    os.makedirs(args.work, exist_ok=True)
    width, height = image_size(ref)
    size = (width // 2 * 2, height // 2 * 2)
    truth = os.path.join(args.work, "truth.png")
    ffmpeg(["-i", ref, "-vf", f"crop={size[0]}:{size[1]}:0:0,format=rgb24", "-frames:v", "1", truth])
    clean = os.path.join(args.work, "clean.mkv")
    lines, failed = [], False

    def record(ok, text):
        nonlocal failed
        failed = failed or not ok
        lines.append(f"{'PASS' if ok else 'FAIL'}  {text}")
        print(lines[-1])

    encode_420(truth, clean, args.work)
    record(True, f"4:2:0 input tags read back from the file: {probe_tags(clean)}")
    # 1. the noise path must not touch the samples (a tiny sigma rounds every noise value to 0)
    noisy = os.path.join(args.work, "noise-zero.mkv")
    add_gaussian_noise(clean, size, 1e-9, 1, noisy, args.work)
    before, after = raw_yuv420(clean), raw_yuv420(noisy)
    changed = sum(1 for x, y in zip(before, after) if x != y)
    record(changed == 0 and len(before) == len(after), f"noise path with zero noise: {changed} of {len(before)} samples changed; tags: {probe_tags(noisy)}")
    # 2. the bitrate path keeps the tags
    degrade_input("bitrate", 30, {"low_video": clean, "truth": truth, "size": size}, args.work, "selfcheck")
    low = os.path.join(args.work, "degraded-bitrate.mkv")
    record(all(read_tags(low).get(k) == v for k, v in EXPECTED_TAGS.items()), f"bitrate path tags: {probe_tags(low)}")
    # 3. the siting tag matches the data: decode with each tag through mpv; the matching tag must reconstruct chroma best
    if args.flayer:
        scores = {}
        for tag in ("left", "center", "topleft"):
            video = os.path.join(args.work, f"tag-{tag}.mkv")
            ffmpeg(["-i", truth, "-vf", TO_YUV420_FILTER + "," + SET_PARAMS, "-frames:v", "1"] + X264_ARGS
                   + [v for v in VIDEO_TAGS[:-1]] + [tag, video])
            out = os.path.join(args.work, f"tag-{tag}.png")
            if os.path.exists(out):
                os.remove(out)
            report, error = shade(args.flayer, video, size, {"shaders": [], "options": {"scale": "lanczos", "cscale": "lanczos"}}, frames=1, out=out)
            if error is not None:
                raise LabError(f"shade failed: {error}")
            metrics = fidelity_metrics(out, truth, args.work, want_chroma=True)
            scores[tag] = (metrics["psnr_u"], metrics["psnr_v"])
        best = max(scores, key=lambda tag: sum(scores[tag]))
        detail = ", ".join(f"{tag}: U {u:.2f} V {v:.2f} dB" for tag, (u, v) in scores.items())
        record(best == CHROMA_SITING, f"chroma siting: data made {CHROMA_SITING}; decoded through mpv with each tag (chroma PSNR vs truth) {detail}; best tag: {best}")
    else:
        lines.append("SKIP  chroma siting decode check (needs --flayer)")
    if args.report:
        write_report(args.report, ["# effect-lab selfcheck", "", f"- Date: {datetime.date.today().isoformat()}", f"- Reference: `{os.path.basename(ref)}`",
                                   f"- ffmpeg: {ffmpeg_version()}", f"- 4:2:0 chroma siting: {CHROMA_SITING_TEXT}", ""] + [f"- {line}" for line in lines])
    return 1 if failed else 0


# --- upscale -----------------------------------------------------------------------------------------
def command_upscale(args):
    chains = with_baseline(load_chains(args.chains), "lanczos", "Lanczos")
    os.makedirs(args.work, exist_ok=True)
    results, prepared, vmaf = score_chains(args, chains, "upscale")
    first = next(iter(prepared.values()))
    keys = ["psnr_y", "ssim_y", "psnr_rgb", "ssim_rgb", "vmaf"]
    texts, warnings = engagement_of(results, chains)
    summary = {}
    for chain in chains:
        entry = results[chain["id"]]
        summary[chain["id"]] = {"420": aggregate(entry, "420", keys), "444": aggregate(entry, "444", keys),
                                "render_ms": None if args.no_render_ms else time_chain_still(args, chain, first),
                                "passes_compiled": mean([v["passes_compiled"] for v in entry["per_ref"].get("420", {}).values()]),
                                "engaged": texts[chain["id"]]}
    base = baseline_of(chains)
    ratio = factor_fraction(args.factor)
    lines = header_block(f"Upscale scoring, factor {args.factor:g}", args, chains=chains, extra_lines=[
        f"- References: {len(prepared)} images from `{os.path.basename(os.path.normpath(args.refs))}`, cropped so that the low-resolution size and the output size are both even integers (factor {ratio.numerator}/{ratio.denominator})",
        f"- Low-resolution input: ground truth downscaled by {args.factor:g} in linear light with ffmpeg (16-bit intermediate, bicubic):",
        f"  `{downscale_filter(*first['low_size'])}`",
        f"- 4:2:0 path: that frame converted with `{TO_YUV420_FILTER}` and stored lossless: `{' '.join(X264_ARGS + VIDEO_TAGS)}`; "
        f"tags read back from the file: {probe_tags(first['low_video'])}",
        "- Each chain renders the 4:2:0 frame at the ground-truth size; the result is compared with the ground truth after conversion of both to rgb24 (the renderer writes RGBA; the alpha plane is not scored). "
        "Luma metrics use Y of BT.709 full-range YCbCr 4:4:4 (`" + TO_YUV444_FULL + ",extractplanes=y`); 'RGB' is PSNR/SSIM across R, G and B.",
        f"- VMAF: {'ffmpeg libvmaf (default model, 4:4:4 BT.709 limited range input)' if vmaf[0] == 'ffmpeg' else ('vmaf command line tool' if vmaf[0] == 'cli' else 'column left empty: ' + str(vmaf[1]))}",
        f"- Baseline: {base['name']} (`scale=lanczos`, no shaders). Every delta is against it.",
        "- Engaged: the chain's picture compared pixel by pixel with the same options without shaders, on every reference (computed by this script); the number of GLSL programs compiled beyond the baseline is extra information, since mpv can serve a program from its compile cache. NO means the shaders did not change the picture.",
        "- GL compiles: GLSL programs mpv compiled for the frame (its own plus the chain's)",
        "- Render ms: " + ("column left empty (--no-render-ms)" if args.no_render_ms else "median of 20 re-renders of the first reference's 4:2:0 frame at the ground-truth size (a separate, single run: indicative only, see the timing report for repeated runs; the frame is a still, so this excludes per-frame upload effects)"),
    ])
    lines += warning_block(warnings)
    header = ["chain", "shaders / options", "engaged", "PSNR Y dB", "Δ", "SSIM Y", "Δ", "PSNR RGB dB", "Δ", "SSIM RGB", "VMAF", "Δ", "render ms", "GL compiles", "n"]
    rows = []
    ref_data = summary[base["id"]]["420"][0] if base else {}
    for chain in chains:
        data = summary[chain["id"]]["420"][0]
        rows.append([chain["name"] + (" (baseline)" if chain is base else ""), chain_label(chain), texts[chain["id"]],
                     fmt(data["psnr_y"]), delta_cell(chain, base, data, ref_data, "psnr_y"), fmt(data["ssim_y"], 4), delta_cell(chain, base, data, ref_data, "ssim_y", 4),
                     fmt(data["psnr_rgb"]), delta_cell(chain, base, data, ref_data, "psnr_rgb"), fmt(data["ssim_rgb"], 4),
                     fmt(data["vmaf"]), delta_cell(chain, base, data, ref_data, "vmaf"), fmt(summary[chain["id"]]["render_ms"]),
                     fmt(summary[chain["id"]]["passes_compiled"], 0), f"{summary[chain['id']]['420'][1]}/{len(prepared)}"])
    lines += ["## 4:2:0 input (real planar video: LUMA and CHROMA hooks apply)", "", md_table(header, rows), ""]
    if args.also_rgb:
        rows = [[chain["name"], fmt(summary[chain["id"]]["444"][0]["psnr_y"]), fmt(summary[chain["id"]]["444"][0]["ssim_y"], 4),
                 fmt(summary[chain["id"]]["444"][0]["psnr_rgb"]), fmt(summary[chain["id"]]["444"][0]["vmaf"])] for chain in chains]
        lines += ["## RGB (4:4:4 PNG) input", "", "LUMA/CHROMA-hooked shaders normally do not run on RGB input.", "",
                  md_table(["chain", "PSNR Y dB", "SSIM Y", "PSNR RGB dB", "VMAF"], rows), ""]
    lines += failure_lines(chains, results) + [MEANING]
    write_report(args.report, lines)
    dump_json(args, {"mode": "upscale", "factor": args.factor, "summary": summary, "options": {c["id"]: c["options"] for c in chains},
                     "results": {key: value["per_ref"] for key, value in results.items()},
                     "failures": {key: value["failures"] for key, value in results.items()}})
    return 0


# --- chroma ------------------------------------------------------------------------------------------
def command_chroma(args):
    chains = load_chains(args.chains)
    os.makedirs(args.work, exist_ok=True)
    results, prepared, _ = score_chains(args, chains, "chroma")
    keys = ["psnr_u", "psnr_v", "psnr_y"]
    base = baseline_of(chains)
    texts, warnings = engagement_of(results, chains)
    summary = {chain["id"]: aggregate(results[chain["id"]], "420", keys) for chain in chains}
    first = next(iter(prepared.values()))
    lines = header_block("Chroma reconstruction scoring", args, chains=chains, extra_lines=[
        f"- References: {len(prepared)} images from `{os.path.basename(os.path.normpath(args.refs))}`, cropped to even size",
        f"- Each image is converted with `{TO_YUV420_FILTER}` and stored lossless as 4:2:0 (`{' '.join(X264_ARGS + VIDEO_TAGS)}`; tags read back: {probe_tags(first['low_video'])}), rendered through each chain at 1:1, "
        f"then compared with the original on the U and V planes of BT.709 full-range 4:4:4 (`{TO_YUV444_FULL}`). The Y column is a sanity check.",
        f"- Baseline: {base['name'] if base else 'none marked'}",
    ])
    lines += warning_block(warnings)
    rows = []
    for chain in chains:
        data, count = summary[chain["id"]]
        ref = summary[base["id"]][0] if base else {}
        rows.append([chain["name"] + (" (baseline)" if chain is base else ""), chain_label(chain), texts[chain["id"]], fmt(data["psnr_u"]), delta_cell(chain, base, data, ref, "psnr_u"),
                     fmt(data["psnr_v"]), delta_cell(chain, base, data, ref, "psnr_v"), fmt(data["psnr_y"]), f"{count}/{len(prepared)}"])
    lines += [md_table(["chain", "shaders / options", "engaged", "PSNR U dB", "Δ", "PSNR V dB", "Δ", "PSNR Y dB", "n"], rows), ""]
    lines += failure_lines(chains, results) + [MEANING]
    write_report(args.report, lines)
    dump_json(args, {"mode": "chroma", "summary": summary, "options": {c["id"]: c["options"] for c in chains},
                     "results": {key: value["per_ref"] for key, value in results.items()},
                     "failures": {key: value["failures"] for key, value in results.items()}})
    return 0


# --- native (1:1) ------------------------------------------------------------------------------------
def parse_degrade(text):
    kind, _, value = text.partition(":")
    try:
        if kind == "none" and not value:
            return "none", None
        if kind == "noise" and float(value) > 0:
            return "noise", float(value)
        if kind == "bitrate" and 0 <= int(value) <= 51:
            return "bitrate", int(value)
        if kind == "banding" and 2 <= int(value) <= 256:
            return "banding", int(value)
    except ValueError:
        pass
    raise LabError("--degrade must be none, noise:<sigma>, bitrate:<crf 0-51> or banding:<levels 2-256>")


def add_gaussian_noise(video, size, sigma, seed, out, directory):
    """Gaussian noise of standard deviation `sigma` (8-bit code values) on every sample of the 4:2:0 frame."""
    raw = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", video, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"],
                         capture_output=True, cwd=directory)
    if raw.returncode != 0 or not raw.stdout:
        raise LabError("could not read the 4:2:0 frame for noise: " + raw.stderr.decode(errors="replace")[-300:])
    rng = random.Random(seed)
    noisy = bytearray(len(raw.stdout))
    for index, value in enumerate(raw.stdout):
        sample = value + round(rng.gauss(0.0, sigma))
        noisy[index] = 0 if sample < 0 else 255 if sample > 255 else sample
    # The raw frame carries no tags of its own. Without them on the input, ffmpeg treats the samples as untagged and converts them
    # to the output's BT.709 tags (measured: 67 % of the samples changed by up to 9 codes with zero noise). The input tags are the
    # clean frame's own, and the encode must not touch the samples: `selfcheck` verifies that.
    input_tags = ["-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "iec61966-2-1", "-color_range", "tv"]
    encoded = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", f"{size[0]}x{size[1]}"]
                             + input_tags + ["-i", "-", "-vf", SET_PARAMS, "-frames:v", "1"] + X264_ARGS + VIDEO_TAGS + [out],
                             input=bytes(noisy), capture_output=True, cwd=directory)
    if encoded.returncode != 0:
        raise LabError("noise encode failed: " + encoded.stderr.decode(errors="replace")[-300:])
    verify_tags(out)


def degrade_input(kind, value, prep, directory, name):
    """The 4:2:0 input the chains see; the truth stays the clean image."""
    clean = prep["low_video"]
    if kind == "none":
        return clean
    out = os.path.join(directory, f"degraded-{kind}.mkv")
    if kind == "banding":
        top = value - 1
        expression = f"round(val*{top}/maxval)*maxval/{top}"
        banded = os.path.join(directory, "banded.png")
        ffmpeg(["-i", prep["truth"], "-vf", f"format=rgb24,lutrgb=r='{expression}':g='{expression}':b='{expression}'", "-frames:v", "1", banded])
        encode_420(banded, out, directory)
    elif kind == "bitrate":
        ffmpeg(["-i", clean, "-vf", SET_PARAMS, "-frames:v", "1", "-c:v", "libx264", "-crf", str(value), "-preset", "slow", "-pix_fmt", "yuv420p"] + VIDEO_TAGS + [out], cwd=directory)
        verify_tags(out)
    else:
        add_gaussian_noise(clean, prep["size"], value, zlib.crc32(name.encode()), out, directory)
    return out


def command_native(args):
    kind, value = parse_degrade(args.degrade)
    chains = with_no_processing(load_chains(args.chains))
    os.makedirs(args.work, exist_ok=True)

    def prepare(ref, directory):
        prep = prepare_chroma_reference(ref, directory)
        prep["low_video"] = degrade_input(kind, value, prep, directory, os.path.basename(directory)) if kind != "none" else prep["low_video"]
        return prep

    results, prepared, vmaf = score_chains(args, chains, "native", prepare)
    keys = ["psnr_y", "ssim_y", "vmaf", "psnr_u", "psnr_v"]
    texts, warnings = engagement_of(results, chains)
    summary = {chain["id"]: aggregate(results[chain["id"]], "420", keys) for chain in chains}
    base = baseline_of(chains)
    first = next(iter(prepared.values()))
    top = (value or 2) - 1
    description = {"none": lambda: "none (the clean lossless 4:2:0 frame)",
                   "noise": lambda: f"Gaussian noise, sigma {value:g} on the 0-255 code-value scale, added to the Y, U and V samples of the 4:2:0 frame (fixed seed per image), clipped to 0-255",
                   "bitrate": lambda: f"x264 -crf {value} (-preset slow, single frame) of the clean 4:2:0 frame",
                   "banding": lambda: f"each of R, G, B quantised to {value} levels (`lutrgb` round(val*{top}/maxval)*maxval/{top}) before the 4:2:0 encode"}[kind]()
    lines = header_block(f"Native (1:1) processing, degradation {args.degrade}", args, chains=chains, extra_lines=[
        f"- References: {len(prepared)} images from `{os.path.basename(os.path.normpath(args.refs))}`, cropped to even size; truth is the CLEAN image",
        f"- Degradation: {description}",
        f"- Input path: truth converted with `{TO_YUV420_FILTER}`, stored lossless (`{' '.join(X264_ARGS + VIDEO_TAGS)}`; tags read back: {probe_tags(first['low_video'])}); the degraded 4:2:0 frame is what each chain renders at 1:1.",
        f"- Scoring against the clean truth after rgb24 conversion: Y of `{TO_YUV444_FULL}`, U and V of the same conversion, VMAF "
        f"({'ffmpeg libvmaf' if vmaf[0] == 'ffmpeg' else ('vmaf CLI' if vmaf[0] == 'cli' else 'not available: ' + str(vmaf[1]))}).",
        "- Baseline: `no processing` (mpv's plain 1:1 render with scale=lanczos and no shaders). Resolution-gated shaders (//!WHEN scale) normally do not engage at 1:1 and are flagged.",
    ])
    lines += warning_block(warnings)
    ref = summary[base["id"]][0]
    rows = []
    for chain in chains:
        data, count = summary[chain["id"]]
        rows.append([chain["name"] + (" (baseline)" if chain is base else ""), chain_label(chain), texts[chain["id"]],
                     fmt(data["psnr_y"]), delta_cell(chain, base, data, ref, "psnr_y"), fmt(data["ssim_y"], 4), delta_cell(chain, base, data, ref, "ssim_y", 4),
                     fmt(data["vmaf"]), delta_cell(chain, base, data, ref, "vmaf"), fmt(data["psnr_u"]), delta_cell(chain, base, data, ref, "psnr_u"),
                     fmt(data["psnr_v"]), delta_cell(chain, base, data, ref, "psnr_v"), f"{count}/{len(prepared)}"])
    lines += [md_table(["chain", "shaders / options", "engaged", "PSNR Y dB", "Δ", "SSIM Y", "Δ", "VMAF", "Δ", "PSNR U dB", "Δ", "PSNR V dB", "Δ", "n"], rows), ""]
    lines += failure_lines(chains, results) + [MEANING]
    write_report(args.report, lines)
    dump_json(args, {"mode": "native", "degrade": args.degrade, "summary": summary, "options": {c["id"]: c["options"] for c in chains},
                     "results": {key: value["per_ref"] for key, value in results.items()},
                     "failures": {key: value["failures"] for key, value in results.items()}})
    return 0


# --- edge (synthetic test cards) ----------------------------------------------------------------------
STEP_CARDS = [("step-v-mid", "v", 64, 191), ("step-h-mid", "h", 64, 191), ("step-d-mid", "d", 64, 191),
              ("step-v-full", "v", 0, 255), ("step-h-full", "h", 0, 255), ("step-d-full", "d", 0, 255)]
LINE_CARDS = [("line-v", "v"), ("line-h", "h")]
LINE_BACKGROUND, LINE_LEVEL = 64, 191
ZONE_NAME = "zoneplate"


def card_pixels(kind, size, low, high):
    """Grey 8-bit samples (rows of bytes) of a low-resolution step card of size x size."""
    rows = []
    for y in range(size):
        row = bytearray(size)
        for x in range(size):
            if kind == "v":
                on = x >= size // 2
            elif kind == "h":
                on = y >= size // 2
            else:
                on = x + y >= size
            row[x] = high if on else low
        rows.append(row)
    return rows


def line_pixels(kind, size):
    rows = []
    for y in range(size):
        row = bytearray([LINE_BACKGROUND]) * size
        for x in range(size):
            if (kind == "v" and x == size // 2) or (kind == "h" and y == size // 2):
                row[x] = LINE_LEVEL
        rows.append(row)
    return rows


def zone_value(u, v, size):
    """Zone plate at low-resolution coordinates (u, v) in pixels: instantaneous frequency reaches Nyquist at radius size/2."""
    dx, dy = u - size / 2, v - size / 2
    r2 = dx * dx + dy * dy
    if r2 > (size / 2) ** 2:
        return 128
    return int(round(128 + 127 * math.cos(math.pi * r2 / size)))


def zone_pixels(size, factor):
    """Zone plate sampled at `factor` times the card resolution (the analytic truth of an ideal upscaler)."""
    out = round(size * factor)
    rows = []
    for yo in range(out):
        v = (yo + 0.5) / factor
        rows.append(bytearray(zone_value((xo + 0.5) / factor, v, size) for xo in range(out)))
    return rows


def write_grey_png(rows, size_w, size_h, path, directory):
    data = bytearray()
    for row in rows:
        for value in row:
            data += bytes((value, value, value))
    result = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{size_w}x{size_h}",
                             "-i", "-", "-frames:v", "1", path], input=bytes(data), capture_output=True, cwd=directory)
    if result.returncode != 0:
        raise LabError("card PNG failed: " + result.stderr.decode(errors="replace")[-300:])


def read_green(path, width, height):
    """The G plane of an RGB image as rows of bytes (the cards are grey)."""
    result = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", path, "-vf", "format=rgb24,extractplanes=g", "-f", "rawvideo", "-pix_fmt", "gray", "-"],
                            capture_output=True)
    if result.returncode != 0 or len(result.stdout) != width * height:
        raise LabError(f"could not read {path} ({len(result.stdout)} bytes for {width}x{height})")
    return [result.stdout[y * width:(y + 1) * width] for y in range(height)]


def edge_profile(rows, kind, out_size, factor, card_size, half_width=24, bin_width=0.25):
    """Edge spread function: [(distance from the edge in output pixels, mean value)] by 0.25 px bins (slanted-edge style projection)."""
    bins = {}
    quarter = out_size // 4
    for y in range(out_size):
        row = rows[y]
        for x in range(out_size):
            if kind == "v":
                if not quarter <= y < out_size - quarter: continue
                d = x + 0.5 - out_size / 2
            elif kind == "h":
                if not quarter <= x < out_size - quarter: continue
                d = y + 0.5 - out_size / 2
            else:
                if abs(x - y) > out_size // 2: continue
                d = ((x + 0.5) + (y + 0.5) - factor * (card_size + 0.5)) / math.sqrt(2)
            if abs(d) > half_width: continue
            key = round(d / bin_width)
            total, count = bins.get(key, (0, 0))
            bins[key] = (total + row[x], count + 1)
    return [(key * bin_width, total / count) for key, (total, count) in sorted(bins.items())]


def step_metrics(profile):
    low_values = [v for d, v in profile if -24 <= d <= -12]
    high_values = [v for d, v in profile if 12 <= d <= 24]
    if not low_values or not high_values:
        return None
    low, high = sum(low_values) / len(low_values), sum(high_values) / len(high_values)
    height = high - low
    if height < 8:
        return None
    values = [v for _, v in profile]
    normalized = [(v - low) / height for v in values]
    def crossing(level, start):
        for index in range(max(start, 1), len(normalized)):
            if normalized[index - 1] < level <= normalized[index]:
                d0, d1 = profile[index - 1][0], profile[index][0]
                t = (level - normalized[index - 1]) / (normalized[index] - normalized[index - 1])
                return d0 + t * (d1 - d0), index
        return None, start
    d10, index10 = crossing(0.1, 1)
    d90, _ = crossing(0.9, index10)
    return {"overshoot_pct": max(0.0, (max(values) - high) / height * 100), "undershoot_pct": max(0.0, (low - min(values)) / height * 100),
            "rise_px": None if d10 is None or d90 is None else d90 - d10, "low": low, "high": high}


def line_metrics(rows, kind, out_size, factor, card_size):
    """Profile across the 1 px line, averaged along it: peak and negative lobes in percent of the line height, FWHM in pixels."""
    centre = factor * (card_size // 2 + 0.5)
    quarter = out_size // 4
    sums = {}
    for y in range(out_size):
        for x in range(out_size):
            if kind == "v":
                if not quarter <= y < out_size - quarter: continue
                d = x + 0.5 - centre
            else:
                if not quarter <= x < out_size - quarter: continue
                d = y + 0.5 - centre
            if abs(d) <= 16:
                total, count = sums.get(round(d * 4), (0, 0))
                sums[round(d * 4)] = (total + rows[y][x], count + 1)
    profile = [(key / 4, total / count) for key, (total, count) in sorted(sums.items())]
    far = [v for d, v in profile if 10 <= abs(d) <= 16]
    if not far:
        return None
    background = sum(far) / len(far)
    height = LINE_LEVEL - LINE_BACKGROUND
    values = [v for _, v in profile]
    peak_index = max(range(len(values)), key=lambda i: values[i])
    half = background + (values[peak_index] - background) / 2
    left = right = None
    for i in range(peak_index, 0, -1):
        if values[i - 1] < half <= values[i]:
            left = profile[i - 1][0] + (half - values[i - 1]) / (values[i] - values[i - 1]) * (profile[i][0] - profile[i - 1][0]); break
    for i in range(peak_index, len(values) - 1):
        if values[i + 1] < half <= values[i]:
            right = profile[i][0] + (values[i] - half) / (values[i] - values[i + 1]) * (profile[i + 1][0] - profile[i][0]); break
    return {"peak_pct": (values[peak_index] - background) / height * 100, "negative_lobe_pct": max(0.0, (background - min(values)) / height * 100),
            "fwhm_px": None if left is None or right is None else right - left}


def psnr_g(distorted, truth, directory):
    graph = "[0:v]format=rgb24,extractplanes=g[a];[1:v]format=rgb24,extractplanes=g[b];[a][b]psnr=stats_file=zone-psnr.txt"
    ffmpeg(["-i", distorted, "-i", truth, "-filter_complex", graph, "-f", "null", "-"], cwd=directory)
    return cap(parse_stats(os.path.join(directory, "zone-psnr.txt")).get("psnr_avg"))


def command_edge(args):
    chains = with_no_processing(load_chains(args.chains))
    ratio = factor_fraction(args.factor)
    card_size = args.card_size
    if card_size % 2 or not 64 <= card_size <= 1024:
        raise LabError("--card-size must be even and between 64 and 1024")
    os.makedirs(args.work, exist_ok=True)
    factors = [Fraction(1)] + ([ratio] if ratio != 1 else [])
    for factor in factors:
        if (card_size * factor).denominator != 1 or (card_size * factor).numerator % 2:
            raise LabError(f"--card-size {card_size} times factor {factor} is not an even integer")
    engagement = Engagement(args.flayer, work=args.work)
    cards = {}
    inputs = {}
    for name, kind, low, high in STEP_CARDS:
        cards[name] = ("step", kind, card_pixels(kind, card_size, low, high))
    for name, kind in LINE_CARDS:
        cards[name] = ("line", kind, line_pixels(kind, card_size))
    cards[ZONE_NAME] = ("zone", None, zone_pixels(card_size, 1))
    for name, (family, kind, rows) in cards.items():
        png = os.path.join(args.work, f"{name}-low.png")
        write_grey_png(rows, card_size, card_size, png, args.work)
        video = os.path.join(args.work, f"{name}-low.mkv")
        encode_420(png, video, args.work)
        inputs[name] = video
    data = {}
    warning_rows = []
    sections = []
    for factor in factors:
        out_size = int(card_size * factor)
        label = "1:1" if factor == 1 else f"x{float(factor):g}"
        zone_truth = os.path.join(args.work, f"zone-truth-{label.replace(':', '-')}.png")
        write_grey_png(zone_pixels(card_size, float(factor)), out_size, out_size, zone_truth, args.work)
        per_chain = {}
        for chain in chains:
            print(f"edge {label} {chain['id']}", file=sys.stderr)
            entry = {"steps": {}, "lines": {}, "zone_psnr": None, "failures": [], "added": []}
            for name, (family, kind, _) in cards.items():
                out = os.path.join(args.work, f"{name}-{chain['id']}-{label.replace(':', '-')}.png")
                if os.path.exists(out):
                    os.remove(out)
                report, error = shade(args.flayer, inputs[name], (out_size, out_size), chain, frames=1, out=out)
                if error is not None or not os.path.exists(out):
                    entry["failures"].append(f"{name}: {error or 'no output'}")
                    continue
                if name == next(iter(cards)):
                    entry["added"].append(engagement.check(chain, inputs[name], (out_size, out_size), report["passesCompiled"], out=out))
                rows = read_green(out, out_size, out_size)
                if family == "step":
                    entry["steps"][name] = step_metrics(edge_profile(rows, kind, out_size, float(factor), card_size))
                elif family == "line":
                    entry["lines"][name] = line_metrics(rows, kind, out_size, float(factor), card_size)
                else:
                    entry["zone_psnr"] = psnr_g(out, zone_truth, args.work)
            per_chain[chain["id"]] = entry
        data[label] = per_chain
        texts = {chain["id"]: engaged_text(per_chain[chain["id"]]["added"], chain["shaders"]) for chain in chains}
        warning_rows += [(chain["name"], texts[chain["id"]], f"at {label}") for chain in chains if chain["shaders"]]
        sections.append((label, out_size, texts))
    warnings = engagement_warnings(warning_rows)
    first_video = inputs[STEP_CARDS[0][0]]
    lines = header_block(f"Edge response on synthetic test cards, 1:1 and x{float(ratio):g}", args, chains=chains, extra_lines=[
        f"- Cards: {card_size}x{card_size} low-resolution grey images, written losslessly as 4:2:0 (`{TO_YUV420_FILTER}`, `{' '.join(X264_ARGS + VIDEO_TAGS)}`; tags read back: {probe_tags(first_video)}). "
        f"Step edges (vertical, horizontal, diagonal) go from 25 % to 75 % grey (64 to 191) and over the full swing (0 to 255); a 1 px line (191 on 64) in each direction; a zone plate (frequency reaches Nyquist at radius {card_size // 2}).",
        "- Each chain renders the card at 1:1 and at the factor; output pixels are read back from the G plane. The edge spread function is built by projecting every pixel within 24 px of the edge "
        "onto the edge normal (0.25 px bins, middle half of the edge only); levels are the plateau means at 12 to 24 px from the edge.",
        "- Overshoot / undershoot: largest excursion above the high level / below the low level, in percent of the measured step height. 10-90 % rise: width in output pixels between the first crossings of 10 % and 90 % of the step. "
        "Full-swing steps are clipped by the 8-bit output range (0 and 255), so their overshoot is understated: use the 25/75 % rows for ringing.",
        "- Ideal rise of a hard step is about 1 px at 1:1 (the step is one pixel) and about the factor in pixels after upscaling; smaller is sharper, but compare it with overshoot.",
        "- Line: peak as percent of the line height (100 = reaches the full line contrast), negative lobes beside it in percent of the line height, FWHM in output pixels (ideal: 1 at 1:1, the factor after upscaling).",
        "- Zone plate: PSNR of the G plane against the ideal analytic zone plate at the output resolution (1:1: the card itself).",
        "- Baseline: `no processing` (mpv's plain render with scale=lanczos and no shaders).",
    ])
    lines += warning_block(warnings)
    for label, out_size, texts in sections:
        per_chain = data[label]
        lines += [f"## {label} (output {out_size}x{out_size})", ""]
        def cell(entry, name):
            metrics = entry["steps"].get(name)
            if not metrics: return "n/a"
            return f"{metrics['overshoot_pct']:.1f} / {metrics['undershoot_pct']:.1f} / {fmt(metrics['rise_px'], 2) or 'n/a'}"
        for title, suffix in (("Step 25 % to 75 % grey: overshoot % / undershoot % / 10-90 % rise px", "mid"), ("Step over the full swing (clipped): overshoot % / undershoot % / rise px", "full")):
            rows = []
            for chain in chains:
                entry = per_chain[chain["id"]]
                rows.append([chain["name"], chain_label(chain), texts[chain["id"]]] + [cell(entry, f"step-{k}-{suffix}") for k in ("v", "h", "d")])
            lines += [f"### {title}", "", md_table(["chain", "shaders / options", "engaged", "vertical", "horizontal", "diagonal"], rows), ""]
        rows = []
        for chain in chains:
            entry = per_chain[chain["id"]]
            def line_cell(name):
                metrics = entry["lines"].get(name)
                return "n/a" if not metrics else f"{metrics['peak_pct']:.0f} / {metrics['negative_lobe_pct']:.1f} / {fmt(metrics['fwhm_px'], 2) or 'n/a'}"
            rows.append([chain["name"], texts[chain["id"]], line_cell("line-v"), line_cell("line-h"), fmt(entry["zone_psnr"])])
        lines += ["### 1 px lines (peak % / negative lobe % / FWHM px) and zone plate", "",
                  md_table(["chain", "engaged", "vertical line", "horizontal line", "zone plate PSNR dB"], rows), ""]
        failures = [(chain["name"], item) for chain in chains for item in per_chain[chain["id"]]["failures"]]
        if failures:
            lines += [f"### Failures at {label}", ""] + [f"- {name}: {item}" for name, item in failures[:30]] + [""]
    lines += [MEANING]
    write_report(args.report, lines)
    dump_json(args, {"mode": "edge", "factor": args.factor, "card_size": card_size, "options": {c["id"]: c["options"] for c in chains}, "data": data})
    return 0


# --- timing ------------------------------------------------------------------------------------------
def parse_sizes(text):
    sizes = []
    for item in text.split(","):
        match = re.fullmatch(r"(\d+)x(\d+)", item.strip())
        if not match:
            raise LabError(f"bad size {item!r}")
        sizes.append((int(match.group(1)), int(match.group(2))))
    return sizes


NOISY_SPREAD = 0.15


def command_timing(args):
    chains = with_baseline(load_chains(args.chains), "lanczos", "Lanczos")
    sizes = parse_sizes(args.sizes)
    fps = video_fps(args.video)
    budget = 1000.0 / fps
    info = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name,width,height,pix_fmt", "-of", "csv=p=0", args.video]).stdout.strip()
    engagement = Engagement(args.flayer, hwdec=args.hwdec, work=os.path.dirname(args.report))
    data = {}
    for size in sizes:
        label = f"{size[0]}x{size[1]}"
        data[label] = {}
        for chain in chains:
            runs, error = [], None
            for repeat in range(args.repeat):
                print(f"{label} {chain['id']} run {repeat + 1}", file=sys.stderr)
                report, error = shade(args.flayer, args.video, size, chain, frames=args.frames, seek=args.seek, hwdec=args.hwdec)
                if error is not None or report is None or report.get("renderMillisecondsMedian") is None:
                    break
                runs.append(report)
            cell = {"error": error, "runs": [
                {"median": r["renderMillisecondsMedian"], "mean": r["renderMillisecondsMean"], "p95": r["renderMillisecondsP95"], "first": r["firstFrameMilliseconds"],
                 "frames": r["frames"], "all": r["renderMillisecondsAll"], "compiles": r["passesCompiled"], "hwdec_current": r.get("hwdecCurrent")} for r in runs]}
            cell["added"] = engagement.check(chain, args.video, size, runs[0]["passesCompiled"], seek=args.seek) if runs else None
            data[label][chain["id"]] = cell
    base = baseline_of(chains)
    hwdec_used = sorted({r["hwdec_current"] for cells in data.values() for cell in cells.values() for r in cell["runs"] if r["hwdec_current"]})
    texts = {label: {chain["id"]: engaged_text([data[label][chain["id"]]["added"]], chain["shaders"]) for chain in chains} for label in data}
    warnings = engagement_warnings([(chain["name"], texts[label][chain["id"]], f"at {label}") for label in data for chain in chains if chain["shaders"] and data[label][chain["id"]]["runs"]])
    lines = header_block("Render timing", args, chains=chains, siting=False, extra_lines=[
        f"- Video: `{os.path.basename(args.video)}` ({info}, {fps:g} fps, frame budget {budget:.2f} ms); the same clip is scaled to every output size",
        f"- Hardware decoding: requested `--hwdec {args.hwdec}`; mpv's hwdec-current in the runs: {', '.join(hwdec_used) or 'unknown'} "
        "(`no` is software decode; `auto` is the player's VideoToolbox path, which hands decoded IOSurfaces to the GL interop)",
        f"- {args.frames} timed frames per run after one untimed compile frame, {args.repeat} run(s) per cell, each run a fresh process. "
        "Per run: median, mean and p95 over frames; per cell: the median of the run medians and of the run p95s, the mean of the run means, and every run median with the spread (max - min over the median). "
        f"A cell whose spread exceeds {NOISY_SPREAD:.0%} is marked NOISY and its number should not be trusted to better than that.",
        "- Each timed frame is a new decoded frame (frame-step); the clock covers only the offscreen render into one persistent target and its completion (glFinish), "
        "not decoding, not presentation, not read-back, not texture or framebuffer allocation. `Δ` is the chain minus the baseline at the same size; "
        "budget % is of the frame time at the video's frame rate.",
        f"- Baseline: {base['name']} (`scale=lanczos`, no shaders).",
        "- Engaged: the chain's picture (one separate untimed render of the first frame at the seek point) compared pixel by pixel with the same options without shaders; "
        "the GLSL programs it added are shown as extra information. User shaders carry `//!WHEN` conditions on the scale ratio; "
        "a chain whose picture is identical did not engage and its timing is just the baseline again.",
    ], renderer_note=f"hwdec {args.hwdec}")
    noisy = []
    sections = []
    for size in sizes:
        label = f"{size[0]}x{size[1]}"
        cells = data[label]
        def stats(cid):
            runs = cells[cid]["runs"]
            if not runs: return None
            medians = [r["median"] for r in runs]
            centre = statistics.median(medians)
            return {"median": centre, "mean": mean([r["mean"] for r in runs]), "p95": statistics.median(r["p95"] for r in runs), "runs": medians,
                    "spread": (max(medians) - min(medians)) / centre if centre else 0.0, "first": statistics.median(r["first"] for r in runs)}
        baseline_stats = stats(base["id"])
        rows = []
        for chain in chains:
            s = stats(chain["id"])
            if s is None:
                rows.append([chain["name"], chain_label(chain), texts[label][chain["id"]], "failed: " + str(cells[chain["id"]]["error"]), "", "", "", "", "", "", "", "", ""])
                continue
            flag = " NOISY" if len(s["runs"]) > 1 and s["spread"] > NOISY_SPREAD else ""
            if flag:
                noisy.append(f"{chain['name']} at {label}: runs {', '.join(f'{v:.2f}' for v in s['runs'])} ms, spread {s['spread']:.0%}")
            dm = None if baseline_stats is None else s["median"] - baseline_stats["median"]
            dp = None if baseline_stats is None else s["p95"] - baseline_stats["p95"]
            rows.append([chain["name"] + (" (baseline)" if chain is base else ""), chain_label(chain), texts[label][chain["id"]], fmt(s["median"]), fmt(s["mean"]), fmt(s["p95"]),
                         " / ".join(f"{v:.2f}" for v in s["runs"]), f"{s['spread']:.0%}{flag}", "baseline" if chain is base else fmt(dm, 2, True),
                         "baseline" if chain is base else fmt(dp, 2, True), fmt(100 * s["median"] / budget, 1), fmt(None if dm is None else 100 * dm / budget, 1, True), fmt(s["first"], 0)])
        sections.append((label, rows))
    if noisy:
        warnings += [f"NOISY: {item}" for item in noisy]
    lines += warning_block(warnings)
    for label, rows in sections:
        lines += [f"## {label}", "", md_table(["chain", "shaders / options", "engaged", "median ms", "mean ms", "p95 ms", "run medians ms", "spread", "Δ median", "Δ p95", "budget % (total)", "budget % (Δ)", "first frame ms"], rows), ""]
    lines += [MEANING]
    write_report(args.report, lines)
    dump_json(args, {"mode": "timing", "fps": fps, "frame_budget_ms": budget, "hwdec_requested": args.hwdec, "hwdec_current": hwdec_used,
                     "options": {c["id"]: c["options"] for c in chains}, "data": data})
    engagement.discard()
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    helps = {"upscale": "Score upscalers: downscale truth by --factor, render at the truth size, compare (PSNR/SSIM/VMAF).",
             "chroma": "Score chroma reconstruction at 1:1 (PSNR on U and V against the original).",
             "native": "Score 1:1 processing of a degraded 4:2:0 input against the CLEAN truth (--degrade).",
             "edge": "Overshoot, undershoot and rise width on synthetic edge, line and zone-plate cards, at 1:1 and at --factor.",
             "timing": "GPU render time per chain and output size (repeated runs, spread, optional hardware decode)."}
    sc = sub.add_parser("selfcheck", help="Check the 4:2:0 test inputs: tags read back, chroma siting, noise path (ffmpeg; --flayer adds the siting decode check).")
    sc.add_argument("--ref", required=True, help="one reference image")
    sc.add_argument("--work", required=True, help="work directory")
    sc.add_argument("--flayer", help="path of the Flayer command line binary (enables the siting decode check)")
    sc.add_argument("--report", help="Markdown report to write")
    for name in ("upscale", "chroma", "native", "edge", "timing"):
        p = sub.add_parser(name, help=helps[name], description=helps[name], formatter_class=argparse.ArgumentDefaultsHelpFormatter)
        p.add_argument("--chains", required=True, help="chains.json (see the top of this script)")
        p.add_argument("--flayer", required=True, help="path of the Flayer command line binary")
        p.add_argument("--report", required=True, help="Markdown report to write")
        p.add_argument("--json", help="also write the raw numbers as JSON")
        if name == "timing":
            p.add_argument("--video", required=True)
            p.add_argument("--sizes", default="1920x1080,2560x1440,3840x2160", help="comma separated output sizes")
            p.add_argument("--frames", type=int, default=60, help="timed frames per run")
            p.add_argument("--seek", type=float, default=0.5)
            p.add_argument("--repeat", type=int, default=3, help="runs per cell; the spread between runs is reported and flagged above 15 percent")
            p.add_argument("--hwdec", choices=["no", "auto"], default="no", help="hardware decode: no (software) or auto (the player's VideoToolbox path)")
        else:
            p.add_argument("--work", required=True, help="work directory (under the lab folder, never /private/tmp)")
        if name in ("upscale", "chroma", "native"):
            p.add_argument("--refs", required=True, help="directory of reference images")
            p.add_argument("--limit", type=int, help="use only the first N reference images")
        if name == "upscale":
            p.add_argument("--factor", type=float, default=2.0, help="upscale factor, integer or not (for example 1.5): the images are cropped so that both sizes are even integers")
            p.add_argument("--also-rgb", action="store_true", help="also score the RGB (4:4:4) input path")
            p.add_argument("--no-render-ms", action="store_true", help="skip the indicative render-time column (use the timing mode for time)")
        if name == "native":
            p.add_argument("--degrade", default="none", help="none | noise:<sigma on the 0-255 scale> | bitrate:<x264 crf> | banding:<levels per channel>")
        if name == "edge":
            p.add_argument("--factor", type=float, default=2.0, help="second output scale next to 1:1")
            p.add_argument("--card-size", type=int, default=256, help="low-resolution card size in pixels (even; times the factor must be an even integer)")
    args = parser.parse_args(argv)
    for attribute in ("refs", "ref", "work", "report", "json", "chains", "video", "flayer"):
        if getattr(args, attribute, None):
            setattr(args, attribute, os.path.abspath(getattr(args, attribute)))
    for tool in ("ffmpeg", "ffprobe"):
        if not shutil.which(tool):
            print(f"{tool} not found on PATH", file=sys.stderr)
            return 2
    if args.flayer and not os.access(args.flayer, os.X_OK):
        print("--flayer is not an executable file", file=sys.stderr)
        return 2
    try:
        return {"selfcheck": command_selfcheck, "upscale": command_upscale, "chroma": command_chroma, "native": command_native, "edge": command_edge, "timing": command_timing}[args.command](args)
    except LabError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
