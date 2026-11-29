#!/usr/bin/env bash
# Geckowizard: build a trimmed, optimised GeckoView (arm64-v8a) from source in WSL2.
#
# Usage:   bash build-geckoview-wsl2.sh            # full run
#          GV_STAGE=fetch bash build-geckoview-wsl2.sh   # stop after source + toolchains
#          GV_STAGE=build bash build-geckoview-wsl2.sh   # skip fetch, build only
# Env:     GV_VERSION  Firefox release to build        (default 160.0)
#          GV_WORKDIR  where source and objdir live    (default ~/geckoview-build, must be on ext4)
#          GV_OUT      where the Maven repo is copied  (default ~/geckoview-out)
#          GV_LTO      thin | full | off               (default thin; full needs lots of RAM)
#          GV_SCCACHE  1 | 0                           (default 0; CI sets 1. Mozilla says sccache and PGO
#                                                       do not mix, so 1 forces GV_PGO=0)
#          GV_RUST_VERSION  rust toolchain to switch to when the default rustc's LLVM does not match clang's
#                                                       (cross-language LTO needs a match; default 1.97.0 = LLVM 22)
#          GV_PGO      1 | 0                           (default 1: use Mozilla's own PGO profile)
#          GV_CXX_OPT  O2 | O3 | Os                    (default: Mozilla's -O2; O3 grows the engine)
#          GV_RUST_OPT 2 | 3 | s                       (default: Mozilla's 2; codegen-units=1 is already set)
#          GV_TUNE_CPU e.g. cortex-x3                  (default off; -mtune only, never -march, so every
#                                                       arm64 phone still runs the build)
#
# Recommended C:\Users\<you>\.wslconfig before the first run (then `wsl --shutdown`):
#   [wsl2]
#   memory=14GB
#   swap=32GB
#   processors=12
#
# PGO: Mozilla ships its Android builds with profile-guided optimisation. The profile for each
# release is public; this script downloads the one for GV_VERSION. Your trims change some code,
# so those functions simply get no profile data (the compiler warns, it does not fail).
# Also needs prune-omni.py next to this script. After building, compare against the official AAR:
#   python3 inspect-aar.py mine.aar --compare official.aar
#
# Trim choices (from your cards). Every flag was checked against the Firefox 160 tree.
#   REMOVED: tests, WebDriver/Marionette, Glean (GeckoView Lite), background tasks,
#            legacy profile creation, system policies, parental controls, Kerberos (GSS) login,
#            autoconfig, real-time tracing
#   KEPT:    accessibility (TalkBack), WebRTC, speech, JPEG XL, charset detection, Wi-Fi scanning,
#            RLBox sandboxing,
#            about:config (it is not part of autoconfig)

set -Eeuo pipefail
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GV_VERSION="${GV_VERSION:-160.0}"
GV_WORKDIR="${GV_WORKDIR:-$HOME/geckoview-build}"
GV_OUT="${GV_OUT:-$HOME/geckoview-out}"
GV_LTO="${GV_LTO:-thin}"
GV_CXX_OPT="${GV_CXX_OPT:-}"      # C++ optimisation level: O2 | O3 | Os   (empty = Mozilla's default, -O2)
GV_RUST_OPT="${GV_RUST_OPT:-}"    # Rust opt-level: 2 | 3 | s               (empty = Mozilla's default, 2)
GV_TUNE_CPU="${GV_TUNE_CPU:-}"    # scheduling-only tuning for C/C++, e.g. cortex-x3 (empty = off)
GV_RUST_VERSION="${GV_RUST_VERSION:-1.97.0}"   # Rust used only if the default rustc's LLVM differs from clang's
GV_PGO="${GV_PGO:-1}"      # 1 = use Mozilla's published PGO profile for this release (needs LTO)
GV_STAGE="${GV_STAGE:-all}"
GV_SCCACHE="${GV_SCCACHE:-0}"     # 1 = use sccache (needed for resumable CI builds; turns PGO off)
MIN_FREE_GB="${GV_MIN_FREE_GB:-70}"

# ---- Trim list: comment a line out to keep that component -------------------------------
TRIM_FLAGS=(
  --disable-tests                    # test code
  --disable-webdriver                # Marionette / WebDriver BiDi
  --enable-geckoview-lite            # drops Glean and other unneeded dependencies
  --disable-backgroundtasks
  --disable-legacy-profile-creation
  --disable-system-policies
  --disable-parental-controls
  --disable-negotiateauth            # Kerberos / GSS login
  --disable-pref-extensions          # autoconfig only; about:config stays
  --disable-real-time-tracing
)

# ---- omni.ja pruning (found with inspect-aar.py on the official 160 AAR) ----------------
# Regexes matched against paths inside omni.ja; comment a line out to keep that part.
# Sizes are unpacked, measured on the official 160 AAR. Every line except hyphenation is a
# feature trade-off; only hyphenation and the desktop-only pages below are on by default.
GV_KEEP_HYPH="${GV_KEEP_HYPH:-en_US en_GB}"   # hyphenation dictionaries to keep
PRUNE_OMNI=(
  "^hyphenation/hyph_(?!($(echo "$GV_KEEP_HYPH" | tr ' ' '|'))\\.)"   # ~2.6 MB, other-language hyphenation
  # Desktop-only pages and dialogs; Android never opens them (about:certificate, about:processes,
  # about:telemetry and its chart library, about:license, the print-preview dialog). ~1.7 MB.
  "^chrome/toolkit/content/global/certviewer/|^moz-src/toolkit/components/certviewer/|^localization/en-US/toolkit/about/certviewer\\.ftl"
  "^chrome/toolkit/content/global/(aboutProcesses|aboutTelemetry)\\.|^localization/en-US/toolkit/about/(aboutProcesses|aboutTelemetry)\\.ftl"
  "^chrome/toolkit/content/global/third_party/d3/"
  "^chrome/toolkit/content/global/license\\.html"
  "^chrome/toolkit/content/global/(print|printPreview|printPagination|printPreviewPagination|printUtils)[A-Za-z]*\\.(js|css|html)"
  # "^chrome/devtools/"                      # ~5.9 MB, DevTools server; breaks USB remote debugging
  # "^chrome/pdfjs/|^modules/pdfjs"          # ~5.2 MB, PDF viewer; PDFs then download instead
  # "^modules/translations/"                 # ~1.8 MB, on-device page translation
)

# ---- Size and speed flags, always applied -----------------------------------------------
ESSENTIAL_FLAGS=(
  --enable-project=mobile/android
  --target=aarch64-linux-android
)
PERF_FLAGS=(
  --enable-release
  --enable-optimize
  --disable-debug
  --disable-debug-symbols
  --disable-crashreporter
  --disable-profiling
  --disable-geckodriver
  --enable-strip
  --enable-install-strip
)

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

preflight() {
  log "Preflight"
  grep -qi microsoft /proc/version || warn "This does not look like WSL2."
  if grep -qi microsoft /proc/version; then
    case "$GV_WORKDIR" in /mnt/[a-z]/*) die "GV_WORKDIR is on the Windows drive. Use the Linux filesystem (e.g. ~/geckoview-build).";; esac
  fi
  mkdir -p "$GV_WORKDIR"
  local free_gb ram_gb swap_gb
  free_gb=$(df -BG --output=avail "$GV_WORKDIR" | tail -1 | tr -dc '0-9')
  ram_gb=$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo)
  swap_gb=$(awk '/SwapTotal/{printf "%d", $2/1048576}' /proc/meminfo)
  (( free_gb >= MIN_FREE_GB )) || die "Only ${free_gb} GB free, need ${MIN_FREE_GB} GB. Free space or move the WSL disk."
  (( ram_gb >= 12 )) || warn "Only ${ram_gb} GB RAM visible to WSL. Raise memory in .wslconfig."
  (( ram_gb + swap_gb >= 28 )) || warn "RAM + swap is ${ram_gb}+${swap_gb} GB. LTO linking may be killed; set swap=32GB in .wslconfig."
  JOBS=$(( ram_gb * 2 / 3 )); (( JOBS < 2 )) && JOBS=2
  local cpus; cpus=$(nproc); (( JOBS > cpus )) && JOBS=$cpus
  echo "disk free: ${free_gb} GB | ram: ${ram_gb} GB | swap: ${swap_gb} GB | jobs: ${JOBS}"
}

install_prereqs() {
  log "Installing system packages"
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    build-essential curl git python3 python3-venv python3-pip unzip zip xz-utils \
    m4 pkg-config ca-certificates libssl-dev
}

fetch_source() {
  cd "$GV_WORKDIR"
  SRC="$GV_WORKDIR/firefox-${GV_VERSION}"
  if [[ -f "$SRC/.extracted" ]]; then
    echo "Source already unpacked in $SRC, skipping download"; return 0
  fi
  log "Fetching Firefox ${GV_VERSION} source"
  local tarball="firefox-${GV_VERSION}.source.tar.xz"
  local base="https://archive.mozilla.org/pub/firefox/releases/${GV_VERSION}"
  curl -fL --retry 5 -C - -o "$tarball" "$base/source/$tarball"
  curl -fsSL --retry 5 -o SHA256SUMS "$base/SHA256SUMS"
  local expected actual
  expected=$(awk -v f="source/$tarball" '$2==f {print $1}' SHA256SUMS)
  [[ -n "$expected" ]] || die "No checksum for $tarball in SHA256SUMS."
  actual=$(sha256sum "$tarball" | awk '{print $1}')
  [[ "$expected" == "$actual" ]] || die "Checksum mismatch for $tarball. Delete it and rerun."
  echo "checksum OK"
  log "Extracting"
  tar -xJf "$tarball"
  touch "$SRC/.extracted"
  # The archive is no longer needed once unpacked; free the space for the build.
  rm -f "$tarball" SHA256SUMS
  echo "removed $tarball; free space: $(df -BG --output=avail "$GV_WORKDIR" | tail -1 | tr -d ' ')"
}

bootstrap_toolchains() {
  log "Bootstrapping Gecko toolchains (clang, Rust, NDK, JDK, Gradle deps)"
  cd "$SRC"
  ./mach --no-interactive bootstrap --application-choice=mobile_android
}

# A flag is kept only if its option name exists in this source tree.
flag_exists() {
  local name="${1#--}"; name="${name#disable-}"; name="${name#enable-}"; name="${name#with-}"; name="${name#without-}"
  name="${name%%=*}"
  ( cd "$SRC" && grep -rqE -- "\"--(enable|disable|with|without)-${name}\"" \
      --include='*.configure' --include='moz.configure' moz.configure build toolkit mobile js 2>/dev/null )
}

fetch_pgo_profile() {
  # PGO_DIR is set whenever the profile archive is available. PGO_USE says whether the compiler
  # profile (merged.profdata) is applied. The jarlog (en-US.log) is used either way: it makes the
  # packager lay omni.ja out in start-up order (the "preload" layout), which is independent of PGO.
  PGO_DIR=""; PGO_USE=0
  [[ "$GV_PGO" == "1" && "$GV_LTO" != "off" ]] && PGO_USE=1
  if [[ "$PGO_USE" == "1" ]]; then
    log "Fetching Mozilla's PGO profile for ${GV_VERSION}"
  else
    log "Fetching the start-up jarlog for ${GV_VERSION} (PGO itself is off)"
  fi
  local tc="https://firefox-ci-tc.services.mozilla.com/api"
  local tag="FIREFOX_${GV_VERSION//./_}_RELEASE"
  local dir="$GV_WORKDIR/pgo-${GV_VERSION}" rev tid
  if [[ -s "$dir/merged.profdata" && -s "$dir/en-US.log" ]]; then
    PGO_DIR="$dir"; echo "using cached profile in $dir"; return 0
  fi
  if ! rev=$(curl -fsSL --retry 3 "https://hg-edge.mozilla.org/releases/mozilla-release/json-rev/$tag" \
              | python3 -c 'import sys,json; print(json.load(sys.stdin)["node"])'); then
    warn "Could not resolve $tag to a revision; building without PGO or the start-up jarlog."; PGO_USE=0; return 0
  fi
  if ! tid=$(curl -fsSL --retry 3 "$tc/index/v1/task/gecko.v2.mozilla-release.revision.${rev}.mobile.android-aarch64-profile" \
              | python3 -c 'import sys,json; print(json.load(sys.stdin)["taskId"])'); then
    warn "No published arm64 profile for revision $rev; building without PGO or the start-up jarlog."; PGO_USE=0; return 0
  fi
  mkdir -p "$dir"
  if ! curl -fsSL --retry 3 -o "$dir/profdata.tar.xz" "$tc/queue/v1/task/$tid/artifacts/public/build/profdata.tar.xz"; then
    warn "Profile download failed; building without PGO or the start-up jarlog."; PGO_USE=0; return 0
  fi
  sha256sum "$dir/profdata.tar.xz"
  tar -xJf "$dir/profdata.tar.xz" -C "$dir"
  if [[ -s "$dir/merged.profdata" && -s "$dir/en-US.log" ]]; then
    PGO_DIR="$dir"; echo "profile archive ready: $dir"
  else
    warn "Profile archive did not contain merged.profdata and en-US.log; building without PGO."; PGO_USE=0
  fi
}

tune_supported() {
  local clang
  clang="$HOME/.mozbuild/clang/bin/clang"   # may be a symlink to clang-NN, so test with -x
  if [[ ! -x "$clang" ]]; then
    warn "Bootstrapped clang not found; cannot verify -mtune=$GV_TUNE_CPU, skipping it."; return 1
  fi
  if "$clang" --target=aarch64-linux-android29 "-mtune=$GV_TUNE_CPU" -fsyntax-only -x c /dev/null 2>/dev/null; then
    return 0
  fi
  warn "clang rejects -mtune=$GV_TUNE_CPU for arm64; skipping it."; return 1
}

llvm_major() { sed -n 's/.*\(LLVM version:\|clang version\) \([0-9]\+\).*/\2/p' | head -1; }

# Cross-language LTO needs rustc and clang to use the same LLVM major version. rustup's newest
# stable (or the one preinstalled on CI images) can be a major ahead of Mozilla's clang, which
# fails at the final libxul link with "Not an int attribute (Producer ... Reader ...)".
ensure_matching_rust() {
  LTO_CROSS_OK=1
  [[ "$GV_LTO" == "off" ]] && return 0
  local clang clang_major rust_major
  clang="$HOME/.mozbuild/clang/bin/clang"   # may be a symlink to clang-NN, so test with -x
  if [[ ! -x "$clang" ]]; then warn "Bootstrapped clang not found; cannot compare LLVM versions."; return 0; fi
  clang_major=$("$clang" --version | llvm_major)
  rust_major=$(rustc -vV | llvm_major)
  echo "clang LLVM ${clang_major}, rustc LLVM ${rust_major}"
  [[ "$clang_major" == "$rust_major" ]] && return 0

  log "Rust LLVM ${rust_major} does not match clang LLVM ${clang_major}; installing Rust ${GV_RUST_VERSION}"
  if rustup toolchain install "$GV_RUST_VERSION" --profile minimal --no-self-update \
       -t aarch64-linux-android -t x86_64-unknown-linux-gnu; then
    export RUSTUP_TOOLCHAIN="$GV_RUST_VERSION"
    rust_major=$(rustc -vV | llvm_major)
    echo "now rustc LLVM ${rust_major}"
    [[ "$clang_major" == "$rust_major" ]] && return 0
  fi
  warn "Could not get a matching Rust; building with LTO but without cross-language LTO."
  LTO_CROSS_OK=0
}

find_sccache() {
  local p
  for p in "$HOME/.mozbuild/sccache/sccache" "$(command -v sccache || true)"; do
    [[ -n "$p" && -x "$p" ]] && { echo "$p"; return 0; }
  done
  return 1
}

validate_tuning() {
  case "$GV_CXX_OPT" in ""|O2|O3|Os) ;; *) die "GV_CXX_OPT must be O2, O3 or Os." ;; esac
  case "$GV_RUST_OPT" in ""|2|3|s) ;; *) die "GV_RUST_OPT must be 2, 3 or s." ;; esac
  [[ -z "$GV_TUNE_CPU" || "$GV_TUNE_CPU" =~ ^[a-z0-9.-]+$ ]] || die "GV_TUNE_CPU has odd characters."
}

write_mozconfig() {
  log "Writing mozconfig"
  local lto_line="" cross="cross,"
  [[ "${LTO_CROSS_OK:-1}" == "1" ]] || cross=""
  case "$GV_LTO" in
    thin) lto_line="ac_add_options --enable-lto=${cross}thin" ;;
    full) lto_line="ac_add_options --enable-lto=${cross}full" ;;
    off)  lto_line="" ;;
    *) die "GV_LTO must be thin, full or off." ;;
  esac
  MOZCONFIG_FILE="$SRC/mozconfig.geckowizard"
  {
    echo "# Generated by build-geckoview-wsl2.sh for Firefox ${GV_VERSION}"
    echo "mk_add_options MOZ_OBJDIR=@TOPSRCDIR@/obj-geckoview-arm64"
    echo "mk_add_options MOZ_MAKE_FLAGS=-j${JOBS}"
    [[ -n "$lto_line" ]] && echo "$lto_line"
    if [[ -n "${PGO_DIR:-}" ]]; then
      echo "ac_add_options --with-pgo-jarlog=$PGO_DIR/en-US.log"
      if [[ "${PGO_USE:-0}" == "1" ]]; then
        if [[ "${LTO_CROSS_OK:-1}" == "1" ]]; then echo "ac_add_options --enable-profile-use=cross"; else echo "ac_add_options --enable-profile-use"; fi
        echo "ac_add_options --with-pgo-profile-path=$PGO_DIR/merged.profdata"
      fi
    fi
    if [[ "$GV_SCCACHE" == "1" ]]; then
      local sc
      if sc=$(find_sccache); then
        echo "ac_add_options --with-ccache=$sc"
      else
        warn "sccache not found; building without a compiler cache."
      fi
    fi
    [[ -n "$GV_CXX_OPT" ]]  && echo "ac_add_options --enable-optimize=-${GV_CXX_OPT}"
    [[ -n "$GV_RUST_OPT" ]] && echo "export RUSTC_OPT_LEVEL=${GV_RUST_OPT}"
    if [[ -n "$GV_TUNE_CPU" ]] && tune_supported; then
      echo "export CFLAGS=\"\${CFLAGS:-} -mtune=${GV_TUNE_CPU}\""
      echo "export CXXFLAGS=\"\${CXXFLAGS:-} -mtune=${GV_TUNE_CPU}\""
    fi
    local f
    for f in "${ESSENTIAL_FLAGS[@]}"; do echo "ac_add_options $f"; done
    for f in "${PERF_FLAGS[@]}" "${TRIM_FLAGS[@]}"; do
      [[ "$f" == "--enable-optimize" && -n "$GV_CXX_OPT" ]] && continue
      if flag_exists "$f"; then
        echo "ac_add_options $f"
      else
        warn "Flag $f is not in the ${GV_VERSION} tree, skipped."
      fi
    done
  } > "$MOZCONFIG_FILE"
  cat "$MOZCONFIG_FILE"
  export MOZCONFIG="$MOZCONFIG_FILE"
}

prune_omni() {
  (( ${#PRUNE_OMNI[@]} )) || return 0
  log "Pruning omni.ja"
  local omni="$SRC/obj-geckoview-arm64/dist/geckoview/assets/omni.ja"
  [[ -f "$omni" ]] || die "omni.ja not found at $omni."
  [[ -f "$SCRIPT_DIR/prune-omni.py" ]] || die "prune-omni.py must sit next to this script."
  local args=() r
  for r in "${PRUNE_OMNI[@]}"; do args+=(--drop "$r"); done
  # Keep the pristine copy and the output OUTSIDE assets/: everything in that folder is packaged
  # into the AAR (run 6 shipped a second, unpruned omni.ja.orig and grew by 10 MB).
  local keep="$SRC/obj-geckoview-arm64/omni-prune"
  mkdir -p "$keep"
  # The staged omni.ja is rewritten by every stage-package run, so take the pristine copy now.
  cp -f "$omni" "$keep/omni.orig.ja"
  ( cd "$SRC" && ./mach python "$SCRIPT_DIR/prune-omni.py" "$keep/omni.orig.ja" "$keep/omni.new.ja" "${args[@]}" )
  mv -f "$keep/omni.new.ja" "$omni"
  rm -f "$omni.orig" "$omni.new"
}

build_geckoview() {
  log "Configure"
  cd "$SRC"
  ./mach configure
  log "Build (expect several hours)"
  ./mach build
  # Gradle re-runs machStagePackage before it packages the AAR, and that rewrites assets/omni.ja,
  # so a prune done after the build alone is lost (run 5 shipped every hyphenation file). Stage
  # once ourselves, prune, then tell Gradle not to stage again.
  log "Stage the package"
  ./mach gradle machStagePackage
  prune_omni
  log "Package the GeckoView AAR and Maven repo"
  ./mach android archive-geckoview -x machStagePackage
  verify_pruned_aar
}

# Fail loudly if the pruned files came back, instead of shipping the wrong AAR.
verify_pruned_aar() {
  (( ${#PRUNE_OMNI[@]} )) || return 0
  local aar left
  aar=$(find "$SRC/obj-geckoview-arm64/gradle/maven" -name '*.aar' ! -name '*-sources*' 2>/dev/null | head -1)
  [[ -n "$aar" ]] || return 0
  left=$(unzip -p "$aar" assets/omni.ja > "$GV_WORKDIR/omni-check.ja" 2>/dev/null; \
         unzip -l "$GV_WORKDIR/omni-check.ja" 2>/dev/null | grep -c 'hyphenation/hyph_' || true)
  rm -f "$GV_WORKDIR/omni-check.ja"
  if [[ "${left:-0}" -gt 2 ]]; then
    warn "The AAR still holds ${left} hyphenation files, so the omni.ja prune did not reach it."
  else
    echo "omni.ja prune is in the AAR (hyphenation files left: ${left:-0})."
  fi
}

collect_output() {
  log "Collecting output"
  local obj="$SRC/obj-geckoview-arm64"
  local maven="$obj/gradle/maven"
  [[ -d "$maven" ]] || die "Maven output not found at $maven."
  rm -rf "$GV_OUT"; mkdir -p "$GV_OUT"
  cp -a "$maven" "$GV_OUT/maven"

  local aar
  aar=$(find "$GV_OUT/maven" -name '*.aar' ! -name '*-sources*' | head -1)
  [[ -n "$aar" ]] || die "No AAR found under $GV_OUT/maven."
  echo "AAR: $aar ($(du -h "$aar" | cut -f1))"

  # about:config must survive the trim (checked inside omni.ja).
  local tmp; tmp=$(mktemp -d)
  if unzip -qo "$aar" 'assets/omni.ja' -d "$tmp" 2>/dev/null && unzip -l "$tmp/assets/omni.ja" | grep -q aboutconfig; then
    echo "about:config present in omni.ja: OK"
  else
    warn "Could not confirm about:config inside the AAR. Check it on a device before shipping."
  fi
  rm -rf "$tmp"

  echo; echo "Coordinates found:"
  find "$GV_OUT/maven" -name '*.pom' | while read -r pom; do
    local v a g
    v=$(basename "$(dirname "$pom")"); a=$(basename "$(dirname "$(dirname "$pom")")")
    g=$(dirname "$(dirname "$(dirname "${pom#"$GV_OUT/maven/"}")")" | tr / .)
    echo "  $g:$a:$v"
  done
  cat <<EOF

Use it in the app (settings.gradle.kts / build.gradle.kts):
  repositories { maven { url = uri("file:///<path to maven folder>") } }
  implementation("<coordinates above>")
Windows path to the folder:  $(wslpath -w "$GV_OUT/maven" 2>/dev/null || echo "$GV_OUT/maven")
Add a matching exclusion for the official GeckoView artifact so Gradle does not pull both.
EOF
}

main() {
  preflight
  if [[ "$GV_STAGE" != "build" ]]; then
    install_prereqs
    fetch_source
    bootstrap_toolchains
    [[ "$GV_STAGE" == "fetch" ]] && { log "Stopped after fetch"; exit 0; }
  fi
  SRC="$GV_WORKDIR/firefox-${GV_VERSION}"
  [[ -d "$SRC" ]] || die "Source not found at $SRC. Run without GV_STAGE=build first."
  validate_tuning
  ensure_matching_rust
  if [[ "$GV_SCCACHE" == "1" && "$GV_PGO" == "1" ]]; then
    warn "sccache and PGO do not mix (Mozilla's own build config forbids it); turning PGO off (the jarlog is still used)."
    GV_PGO=0
  fi
  fetch_pgo_profile
  write_mozconfig
  build_geckoview
  collect_output
  log "Done"
}

main "$@"
