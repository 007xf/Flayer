# mpv patches

The three files in this folder are upstream mpv commits, unchanged, as downloaded from
`https://github.com/mpv-player/mpv/commit/<revision>.patch?full_index=1`. Flayer's libmpv is built from the mpv v0.41.0
source with exactly these patches by `scripts/build-patched-mpv.py`, which verifies each file against the SHA-256 value
listed in the script before it applies it (and downloads the file again if the committed copy does not match). mpv is
licensed under the GNU GPL version 2 or later; see THIRD_PARTY_NOTICES.md and docs/SOURCES.md.

| File | Upstream revision | SHA-256 | Upstream subject line |
| --- | --- | --- | --- |
| `01 Vapoursynth compatibility.patch` | `75b2ccfeb1ce4ed5a40ac9860fa74f3d1265e13f` | `3906b98b02071a0d5747a400406494ca69cef7afd8d3eee4a99fdbe40dc90c1f` | `vf_vapoursynth: update for VapourSynth R74` |
| `02 CoreAudio device UAF.patch` | `c5d391adba7bd024954d0df1e0405f5749f4d4ca` | `769b218df220738cc1cf9f81cf696c16518c5dfe56a5ef028e33b22536e0e924` | `ao_coreaudio: register hotplug after succesful audiounit init` (the spelling is upstream's) |
| `03 ICC BT1886 NaN.patch` | `47f81c8d7e5edbb20a5b23c76b33a098335e595a` | `7bf07aaffb52a50c2fa93cb17029b0aac39e9ddf4aa8460637963cb41801ba3e` | `lcms: avoid NaN when building BT.1886 transfer curves` |

The file names are Flayer's own labels, not upstream's. The commit headers (author name and address) are kept as
upstream wrote them; see section 2 of docs/SOURCES.md.
