# GeckoView build tools

Scripts for building a trimmed, optimised GeckoView 160 (arm64-v8a) from source in WSL2 and for
finding out what takes space in the result.

| File | What it does |
| --- | --- |
| `build-geckoview-wsl2.sh` | Downloads the Firefox source, builds GeckoView with the trims below and Mozilla's PGO profile, and writes a local Maven repository. |
| `prune-omni.py` | Called by the build script. Removes chosen paths from `omni.ja` and keeps Mozilla's preload layout. |
| `inspect-aar.py` | Size report for any AAR: parts, native libraries, `omni.ja`, Java packages, trim candidates. `--compare` shows what a build saved. |

## Run

Set `swap=32GB` and `memory=14GB` in `C:\Users\<you>\.wslconfig`, then in Ubuntu on WSL2 (keep the
files on the Linux disk, about 70 GB free):

```
bash build-geckoview-wsl2.sh
python3 inspect-aar.py ~/geckoview-out/maven/.../geckoview.aar --compare official.aar
```

Options are environment variables: `GV_VERSION`, `GV_WORKDIR`, `GV_OUT`, `GV_LTO` (`thin`, `full`,
`off`), `GV_PGO` (`1` or `0`), `GV_STAGE` (`all`, `fetch`, `build`).

Optional compiler tuning, all off by default (Mozilla's own settings are kept): `GV_CXX_OPT`
(`O2`, `O3`, `Os`), `GV_RUST_OPT` (`2`, `3`, `s`) and `GV_TUNE_CPU` (for example `cortex-x3`;
scheduling only, never raises the minimum CPU, and skipped if clang rejects it).

## Trims

- Removed: tests, WebDriver, GeckoView Lite (no Glean), background tasks, legacy profile creation,
  system policies, parental controls, Kerberos login, autoconfig, real-time tracing, non-English
  hyphenation dictionaries.
- Kept: accessibility (TalkBack), WebRTC, speech, JPEG XL, charset detection, Wi-Fi scanning, RLBox
  sandboxing, `about:config`, DevTools server, pdf.js, translations.
- Always on: cross-language LTO, release build, stripped, no crash reporter, en-US only, arm64 only.

GeckoView is built from Mozilla's source and is licensed under the Mozilla Public License 2.0.
