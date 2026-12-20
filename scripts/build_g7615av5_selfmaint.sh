#!/usr/bin/env bash
# Build ZWRT for the ZTE ZXHN G7615AV5 from pure upstream fxfall/ZWRT: the self-maintained recipe.
#
# What goes into the image (agreed with the device owner on 2026-12-20):
#   - upstream fxfall/ZWRT at the pinned commit (carries the Wi-Fi WOE stall fixes)
#   - this toolkit's ZTE-BootWeb support, so online sysupgrade and rollback keep working
#   - kernel BTF + honk (official ARM64 static honk-core) with its LuCI page, off by default
#   - AdGuard Home with its LuCI page
#   - Vantage theme and dashboard; the stock themes are removed
#   - USB storage, Diskman, Samba4, vsftpd, DDNS, UPnP, WOL, IPTV, Lumen, Prism, FlowProxy
#   - NOT included: FileTransfer, CIFS, Argon, WinBox, Design, the CPU frequency page, TTYD,
#     ramfree, vlmcsd, OpenVPN, fwupdate, usteer, and the FTTR-master / Mesh default-on script
#
# The same script runs in GitHub Actions (.github/workflows/build-g7615av5-selfmaint.yml) and in a
# local Linux or WSL tree, so a local run rehearses exactly what CI does.
#
#   usage: scripts/build_g7615av5_selfmaint.sh <ZWRT source tree>
#
#   The source tree must already be checked out at the pinned commit. Run as a normal user
#   (OpenWrt refuses to build as root).
#
#   Environment:
#     OUT_DIR       where image, manifest and checksums are copied (default: <tree>/../release_assets)
#     JOBS          parallel make jobs (default: nproc)
#     TOOLKIT_DIR   checkout of this repository (default: the folder above this script)
#     START_FROM    skip the phases before this number (default: 1)
#     STOP_AFTER    exit after this phase, for a rehearsal without the long compile (default: 7)
#
#   Every phase is safe to repeat on the same tree. After a failed build, fix the cause and run the
#   script again: the build resumes from the packages that are already done.
#
# Nothing personal (PON identity, PPPoE credentials, Wi-Fi keys, subscriptions) belongs in this
# script or in this repository.

set -euo pipefail
LAST_FAILED=""
umask 022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG=C.UTF-8 LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# ---- pinned inputs: change these deliberately, one at a time -------------------------
UPSTREAM_SHA="${UPSTREAM_SHA:-e8e63f4f56f3730b70940c5638a4180b1c84834e}"
HONK_PKGS_REPO="${HONK_PKGS_REPO:-https://github.com/daeuniverse/openwrt-packages.git}"
HONK_PKGS_SHA="${HONK_PKGS_SHA:-2feceaca37f9f54754a95a574a86220f508854ac}"
HONK_TAG="${HONK_TAG:-v0.1.0-beta.7}"
HONK_VERSION="${HONK_VERSION:-0.1.0_beta7}"
HONK_ASSET="honk-core-${HONK_TAG}-aarch64-unknown-linux-musl-full.tar.gz"
HONK_SHA256="${HONK_SHA256:-27f7ec240766f0147f309dcd46393bb8a20c7661140523a202574d89309e398d}"
VANTAGE_REPO="${VANTAGE_REPO:-https://github.com/anothaDev/luci-theme-vantage.git}"
VANTAGE_SHA="${VANTAGE_SHA:-94995f023d6551c921c34f977f588779fd4d7dde}"
MAC80211_VERSION="6.18.67"      # backports version that patches/mac80211 was verified against
KERNEL_LIMIT=$((16384 * 1024))  # KERNEL_SIZE in target/linux/zte/image/boards/community/zte_g7615av5.mk

if [ "${1:-}" = "--show-pins" ]; then  # prints the pins as shell assignments, for the workflow
  for v in UPSTREAM_SHA HONK_PKGS_SHA HONK_TAG HONK_VERSION HONK_SHA256 VANTAGE_SHA; do
    eval "printf '%s=%s\\n' $v \"\$$v\""
  done
  exit 0
fi

step() { printf '\n===== %s  [%s] =====\n' "$1" "$(date +%H:%M:%S)"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

run_phase() {  # $1 = phase number, $2 = title; honours START_FROM
  [ "$1" -ge "$START_FROM" ] || return 0
  step "$1/7  $2"
}
phase_done() {
  [ "$1" -lt "$STOP_AFTER" ] || { info "STOP_AFTER=$STOP_AFTER: stopping here"; exit 0; }
}

# Run a command quietly and show only the end of its output. Returns the command's own status.
run_quiet() {  # $1 = lines to show, rest = command
  local n="$1" log rc=0
  shift
  log="$(mktemp "$TMP/quiet.XXXXXX")"
  "$@" > "$log" 2>&1 || rc=$?
  tr '\r' '\n' < "$log" | grep -vE '^\s*$' | tail -n "$n" || true
  rm -f "$log"
  return "$rc"
}

# Run a make target with the output streamed. If it fails, the same target is tried once more with
# an empty stdin, the way the other build recipes of this toolkit do.
make_step() {  # $1 = make target (empty for the whole build), $2 = label
  local target="${1:-}" rc=0
  info "$2"
  CURRENT_TARGET="$target"
  ( set +o pipefail; yes "" | make ${target:+"$target"} -j"$JOBS" 2>&1 | stdbuf -oL tr '\r' '\n'; exit "${PIPESTATUS[1]}" ) || rc=$?
  if [ "$rc" -ne 0 ]; then
    info "exit code $rc; trying the same target once more with an empty standard input"
    rc=0
    make ${target:+"$target"} -j"$JOBS" < /dev/null 2>&1 | stdbuf -oL tr '\r' '\n' || rc=${PIPESTATUS[0]}
  fi
  return "$rc"
}

# Check out exactly one commit. A short commit id cannot be fetched, so only full ids are accepted.
fetch_pinned() {  # $1 = repository, $2 = full commit id, $3 = new directory
  local repo="$1" sha="$2" dir="$3"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "not a full 40-character commit id: '$sha' ($repo)"
  rm -rf "$dir"
  mkdir -p "$dir"
  git init -q "$dir"
  git -C "$dir" remote add origin "$repo"
  local try
  for try in 1 2 3; do
    if git -C "$dir" fetch -q --depth 1 origin "$sha"; then break; fi
    [ "$try" -lt 3 ] || die "cannot fetch $sha from $repo"
    sleep 15   # a shaky line to GitHub gets two more chances
  done
  git -C "$dir" checkout -q --detach FETCH_HEAD
  [ "$(git -C "$dir" rev-parse HEAD)" = "$sha" ] || die "$repo is not at $sha after checkout"
}

# Copy overlay directories into files/, whatever line endings or permissions the checkout has.
stage_overlay() {  # $@ = overlay directories (later ones win)
  local d f
  rm -rf files
  mkdir -p files
  for d in "$@"; do
    [ -d "$d" ] || die "overlay directory missing: $d"
    (cd "$d" && find . -type f ! -path '*/.git*') | while read -r f; do
      case "$f" in
        ./www/luci-static/resources/winbox/addons.json) continue ;;  # left over from the WinBox theme
      esac
      mkdir -p "files/$(dirname "$f")"
      tr -d '\r' < "$d/$f" > "files/$f"
    done
  done
  find files -type d -exec chmod 0755 {} +
  find files -type f -exec chmod 0644 {} +
  [ ! -d files/etc/uci-defaults ] || find files/etc/uci-defaults -type f -exec chmod 0755 {} +
  return 0
}

CURRENT_TARGET="__none__"   # make target that was running when the build failed
build_failed() {
  local f n=0
  set +e
  mkdir -p "$DIAG_DIR"
  {
    echo "== source tree changes =="
    git status --short 2>/dev/null | grep -vE '^\?\? (build_dir|staging_dir|tmp|bin|dl|feeds|logs|files|package/feeds)' | head -n 80
    echo; echo "== disk and memory =="
    df -h "$SRC" | tail -n 2; free -m | sed -n '1,3p'
  } > "$DIAG_DIR/tree-state.txt" 2>&1
  if [ -d logs ]; then
    while IFS= read -r f; do
      n=$((n + 1)); [ "$n" -le 8 ] || break
      echo "===== $f (last 80 lines) ====="; tail -n 80 "$f"
    done < <(find logs -type f -name '*.txt' -mmin -240 2>/dev/null | xargs -r grep -lE '(^|[[:space:]])(error:|fatal error:)|Error [0-9]|FAILED|\*\*\* \[' 2>/dev/null) > "$DIAG_DIR/failing-logs.txt"
    echo "wrote $DIAG_DIR/failing-logs.txt"
  fi
  if [ "$CURRENT_TARGET" != "__none__" ]; then
    # The same target one job at a time with full output, to show the exact failing command.
    if [ -z "$CURRENT_TARGET" ]; then
      timeout 1200 make -j1 V=s > "$DIAG_DIR/retry-j1.log" 2>&1
    else
      timeout 1200 make -j1 V=s "$CURRENT_TARGET" > "$DIAG_DIR/retry-j1.log" 2>&1
    fi
    echo "----- single-job retry of '${CURRENT_TARGET:-the whole build}': last lines (full text in $DIAG_DIR/retry-j1.log) -----"
    tail -n 40 "$DIAG_DIR/retry-j1.log" 2>/dev/null | cut -c1-220
  else
    [ -z "${LAST_FAILED:-}" ] || echo "----- last command that returned an error: $LAST_FAILED -----"
  fi
  return 0
}
selfmaint_exit() {
  local rc="$1"
  if [ "$rc" -ne 0 ]; then build_failed; fi
  rm -rf "$TMP"
  [ "$rc" -ne 0 ] || exit 0
  printf '\n[RESULT] FAILED (exit %s). Diagnostics in %s\n' "$rc" "$DIAG_DIR" >&2
  exit 1
}

# ---- 0: checks ------------------------------------------------------------------------
START_FROM="${START_FROM:-1}"
STOP_AFTER="${STOP_AFTER:-7}"
JOBS="${JOBS:-$(nproc)}"
export JOBS

[ -n "${1:-}" ] || die "usage: $0 <ZWRT source tree checked out at the pinned commit>"
SRC="$(cd "$1" && pwd)"
[ -f "$SRC/feeds.conf.default" ] || die "$SRC is not a ZWRT source tree"
OUT_DIR="${OUT_DIR:-$SRC/../release_assets}"
OUT_DIR="$(mkdir -p "$OUT_DIR" && cd "$OUT_DIR" && pwd)"
DIAG_DIR="${DIAG_DIR:-$OUT_DIR/diagnostics}"
SHORT_SHA="${UPSTREAM_SHA:0:10}"
ZWRT_OUT="bin/targets/zte/zx279133"
TMP="$(mktemp -d)"
trap 'selfmaint_exit $?' EXIT
# Remembered, not printed: the last command that returned an error, for the diagnostics.
trap 'LAST_FAILED="$(printf '%s' "${BASH_COMMAND}" | head -c 160) (line ${LINENO})"' ERR

run_phase 0 "checks"
[ "$(id -u)" -ne 0 ] || die "OpenWrt refuses to build as root; run this as a normal user"
for f in \
  scripts/apply_bootweb_support.sh scripts/apply_upstream_cve_updates.sh tools/zte_boot.c \
  files/etc/uci-defaults/95-zwrt-g7615av5-tuning \
  files/usr/share/nftables.d/chain-post/raw_prerouting/20-lan-multicast-notrack.nft \
  files-selfmaint/etc/uci-defaults/96-zwrt-theme-fallback \
  patches/mac80211/440-linux-7.2-mac80211-trace-strncpy.patch; do
  [ -f "$TOOLKIT_DIR/$f" ] || die "missing $f in the toolkit checkout ($TOOLKIT_DIR)"
done
for c in git curl wget python3 tar readelf sha256sum; do
  command -v "$c" >/dev/null 2>&1 || die "missing tool on this machine: $c"
done
cd "$SRC"
[ "$(git rev-parse HEAD)" = "$UPSTREAM_SHA" ] || die "source tree is at $(git rev-parse HEAD), expected $UPSTREAM_SHA"
info "upstream: $(git log -1 --format='%h %cd %s' --date=short | cut -c1-110)"
info "jobs=$JOBS   toolkit=$TOOLKIT_DIR   output=$OUT_DIR"
if [ -e staging_dir ] || [ -e .config ]; then info "build state from an earlier run found: resuming"; fi
phase_done 0

# ---- 1: source patches ----------------------------------------------------------------
run_phase 1 "source patches: security updates, Wi-Fi driver build fix, ccache compression"
rc=0
for attempt in 1 2 3; do
  rc=0
  bash "$TOOLKIT_DIR/scripts/apply_upstream_cve_updates.sh" "$SRC" > "$TMP/cve.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && break
  [ "$attempt" -lt 3 ] || break
  info "the security update script failed (exit $rc), trying again in 20 s"
  sleep 20
done
grep -vE '^\s*$' "$TMP/cve.log" | tail -n 12
[ "$rc" -eq 0 ] || die "the security update script failed (exit $rc)"

mac_ver="$(sed -n 's/^PKG_VERSION:=//p' package/kernel/mac80211/Makefile | head -n1)"
[ "$mac_ver" = "$MAC80211_VERSION" ] || die "mac80211 is $mac_ver; patches/mac80211 was verified against $MAC80211_VERSION only. Re-verify the patches before building."
mkdir -p package/kernel/mac80211/patches/build
for p in "$TOOLKIT_DIR"/patches/mac80211/*.patch; do
  dest="package/kernel/mac80211/patches/build/$(basename "$p")"
  tr -d '\r' < "$p" > "$dest"
  chmod 0644 "$dest"
  info "mac80211 patch staged: $(basename "$p")"
done

# With kernel debug info on, OpenWrt's uncompressed ccache objects blow through the cache size.
if grep -q '^[[:space:]]*export CCACHE_NOCOMPRESS:=true' rules.mk; then
  sed -i 's/^\([[:space:]]*\)export CCACHE_NOCOMPRESS:=true/\1# export CCACHE_NOCOMPRESS:=true  # self-maintained build: let ccache compress (kernel BTF objects)/' rules.mk
fi
grep -q '^[[:space:]]*export CCACHE_NOCOMPRESS:=true' rules.mk && die "could not switch off CCACHE_NOCOMPRESS in rules.mk"
info "ccache: compression left enabled"
phase_done 1

# ---- 2: rootfs overlay ----------------------------------------------------------------
run_phase 2 "rootfs overlay: first-boot tuning of the toolkit and the theme fallback; no FTTR-master script"
stage_overlay "$TOOLKIT_DIR/files" "$TOOLKIT_DIR/files-selfmaint"
[ ! -e files/etc/uci-defaults/98-zwrt-fttr-master ] || die "the FTTR-master script must not be staged"
[ ! -e files/www/luci-static/resources/winbox ] || die "WinBox leftovers in the overlay"
for s in files/etc/uci-defaults/*; do sh -n "$s" || die "syntax error in $s"; done
info "staged:"
find files -type f -printf '    %m %P\n' | sort -k2
phase_done 2

# ---- 3: packages that are not in the upstream tree ------------------------------------
run_phase 3 "stage honk (official ARM64 static binary) and the Vantage theme, both pinned"
fetch_pinned "$HONK_PKGS_REPO" "$HONK_PKGS_SHA" "$TMP/honkpkgs"
rm -rf package/daeuniverse package/vantage
mkdir -p package/daeuniverse package/vantage
for pkg in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin; do
  [ -d "$TMP/honkpkgs/$pkg" ] || die "$HONK_PKGS_REPO at ${HONK_PKGS_SHA:0:10} has no $pkg/"
  cp -a "$TMP/honkpkgs/$pkg" package/daeuniverse/
done

# The kernel gets BTF built in, so honk must not pull the separate vmlinux-btf blob package.
rm -rf package/daeuniverse/honk/src
sed -i 's/+vmlinux-btf\([[:space:]]\|$\)/+vmlinux-btf-builtin\1/g' package/daeuniverse/honk/Makefile
grep -Fq '+vmlinux-btf-builtin' package/daeuniverse/honk/Makefile || die "honk Makefile: the vmlinux-btf dependency was not rewritten"

# honk-core: the official release binary, accepted only with the checksum pinned above.
mkdir -p dl package/daeuniverse/honk/src
if [ ! -f "dl/$HONK_ASSET" ] || ! printf '%s  %s\n' "$HONK_SHA256" "dl/$HONK_ASSET" | sha256sum -c - >/dev/null 2>&1; then
  curl -fsSL --retry 5 --retry-delay 5 -o "dl/$HONK_ASSET.part" \
    "https://github.com/daeuniverse/honk/releases/download/$HONK_TAG/$HONK_ASSET" || die "download of $HONK_ASSET failed"
  printf '%s  %s\n' "$HONK_SHA256" "dl/$HONK_ASSET.part" | sha256sum -c - || die "$HONK_ASSET does not match the pinned SHA-256"
  mv -f "dl/$HONK_ASSET.part" "dl/$HONK_ASSET"
fi
info "$HONK_ASSET: checksum matches the pinned value"
mkdir -p "$TMP/honkbin"
tar -xzf "dl/$HONK_ASSET" -C "$TMP/honkbin"
bin="$(find "$TMP/honkbin" -maxdepth 2 -type f -name honk-core | head -n1 || true)"
lic="$(find "$TMP/honkbin" -maxdepth 2 -type f -name LICENSE | head -n1 || true)"
[ -n "$bin" ] && [ -n "$lic" ] || die "honk-core or LICENSE is not inside the release archive"
readelf -h "$bin" | grep -q 'AArch64' || die "honk-core in $HONK_ASSET is not an AArch64 program"
grep -aq "$HONK_TAG" "$bin" || die "honk-core does not contain the version $HONK_TAG"
grep -aq 'index.html' "$bin" || die "honk-core does not contain the dashboard"
install -m 0755 "$bin" package/daeuniverse/honk/src/honk-core
install -m 0644 "$lic" package/daeuniverse/honk/src/LICENSE
HONK_BIN_SHA256="$(sha256sum package/daeuniverse/honk/src/honk-core | cut -d' ' -f1)"
info "honk-core $(du -m "$bin" | cut -f1) MB: AArch64, version $HONK_TAG, dashboard inside, sha256 ${HONK_BIN_SHA256:0:16}..."
export HONK_VERSION HONK_GIT_TAG="$HONK_TAG"
# The binary is ready: the build step only has to check that it is there.
python3 - package/daeuniverse/honk/Makefile <<'PY'
import re, sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
replacement = (
    "# Prebuilt static musl binary is already stripped; skip sstrip.\n"
    "RSTRIP:=:\n\n"
    "define Build/Compile\n"
    '\t@test -x "$(PKG_BUILD_DIR)/honk-core"\n'
    "endef"
)
s2, n = re.subn(r"(?ms)^define Build/Compile\n.*?^endef", replacement, s, count=1)
if n != 1:
    raise SystemExit(f"expected exactly one Build/Compile block in {p}, found {n}")
p.write_text(s2, encoding="utf-8")
PY
chmod -R a+rX,go-w package/daeuniverse
find package/daeuniverse \( -path "*/files/*.init" -o -path "*/files/*.uci-defaults" \
  -o -path "*/etc/init.d/*" -o -path "*/etc/uci-defaults/*" \) -type f -exec chmod 0755 {} +

fetch_pinned "$VANTAGE_REPO" "$VANTAGE_SHA" "$TMP/vantage"
for pkg in luci-theme-vantage luci-app-vantage; do
  [ -d "$TMP/vantage/$pkg" ] || die "$VANTAGE_REPO at ${VANTAGE_SHA:0:10} has no $pkg/"
  cp -a "$TMP/vantage/$pkg" package/vantage/
done
chmod -R a+rX,go-w package/vantage
find package/vantage \( -path "*/etc/uci-defaults/*" -o -path "*/etc/init.d/*" \
  -o -path "*/root/usr/libexec/*" \) -type f -exec chmod 0755 {} +
info "staged honk packages: $(ls package/daeuniverse | tr '\n' ' ')"
info "staged Vantage $(sed -n 's/^PKG_VERSION:=//p' package/vantage/luci-theme-vantage/Makefile | head -n1) at ${VANTAGE_SHA:0:10}: $(ls package/vantage | tr '\n' ' ')"
phase_done 3

# ---- 4: feeds -------------------------------------------------------------------------
run_phase 4 "feeds: update and install, then drop two unused sub-packages that drag in Python and mail tools"
run_quiet 8 ./scripts/feeds update -a || die "feeds update failed"
python3 - <<'PY'
import re
from pathlib import Path

def edit(path, must_go_away, rewrite):
    p = Path(path)
    if not p.is_file():
        raise SystemExit(f"{path} is missing; the feed layout changed, check this step")
    s = p.read_text(encoding="utf-8")
    if must_go_away.split("|")[0] not in s:
        print(f"    {path}: nothing to trim")
        return
    s2 = rewrite(s)
    for token in must_go_away.split("|"):
        if token in s2:
            raise SystemExit(f"'{token}' is still referenced in {path} after trimming")
    p.write_text(s2, encoding="utf-8")
    print(f"    {path}: trimmed")

# i2c-tools also builds python3-smbus, which needs host Python and a full target Python, although
# python3-smbus is not part of the image.
def i2c(s):
    s = re.sub(r"(?m)^PYTHON3_PKG_BUILD:=.*\n", "", s)
    s = re.sub(r"(?m)^PKG_BUILD_DEPENDS:=python-setuptools/host\n", "", s)
    s = re.sub(r"(?m)^include \.\./\.\./lang/python/python3-package\.mk\n", "", s)
    s = re.sub(r"(?m)^PYTHON3_PKG_.*\n", "", s)
    s = re.sub(r"(?ms)^define Package/python3-smbus\n.*?^endef\n*", "", s)
    s = re.sub(r"(?ms)^define Package/python3-smbus/description\n.*?^endef\n*", "", s)
    s = re.sub(r"(?ms)^define Build/Install\n\t\$\(call Py3Build/Install\)\nendef\n*", "", s)
    s = re.sub(r"(?m)^\t\$\(call Py3Build/Compile\)\n", "", s)
    s = re.sub(r"(?m)^\$\(eval \$\(call Py3Package,python3-smbus\)\)\n", "", s)
    s = re.sub(r"(?m)^\$\(eval \$\(call BuildPackage,python3-smbus\)\)\n", "", s)
    return s
edit("feeds/packages/utils/i2c-tools/Makefile", "python3|Py3", i2c)

# smartd-mail is not part of the image, but compiling smartmontools (needed by Diskman) would
# also build msmtp and nail for it.
def smart(s):
    s = re.sub(r"(?ms)^define Package/smartd-mail\n.*?^endef\n*", "", s)
    s = re.sub(r"(?ms)^define Package/smartd-mail/description\n.*?^endef\n*", "", s)
    s = re.sub(r"(?ms)^define Package/smartd-mail/install\n.*?^endef\n*", "", s)
    s = re.sub(r"(?m)^\$\(eval \$\(call BuildPackage,smartd-mail\)\)\n", "", s)
    return s
edit("feeds/packages/utils/smartmontools/Makefile", "smartd-mail|msmtp|+nail", smart)
PY
run_quiet 3 ./scripts/feeds install -a || die "feeds install failed"
for p in package/feeds/packages/adguardhome package/feeds/packages/samba4 package/feeds/packages/vsftpd \
  package/feeds/luci/luci-app-diskman package/feeds/luci/luci-app-samba4 package/feeds/luci/luci-app-adguardhome \
  package/feeds/packages/ddns-scripts package/kernel/mac80211; do
  [ -e "$p/Makefile" ] || die "feed package missing after install: $p"
done
# The packages staged above must not also come from a feed: the feed copy would win.
for n in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin luci-theme-vantage luci-app-vantage; do
  hits="$(find package/feeds -maxdepth 3 -name "$n" 2>/dev/null | head -n 3 | tr '\n' ' ' || true)"
  [ -z "$hits" ] || die "$n is also defined in a feed ($hits); the staged copy would be overridden"
done
phase_done 4

# ---- 5: package selection -------------------------------------------------------------
run_phase 5 "package selection and its resolution"
cat > .config.requested <<'EOF'
CONFIG_TARGET_zte=y
CONFIG_TARGET_zte_zx279133=y
CONFIG_TARGET_zte_zx279133_DEVICE_zte_g7615av5=y
# CONFIG_TARGET_ROOTFS_INITRAMFS is not set
CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024
CONFIG_DEVEL=y
CONFIG_CCACHE=y
CONFIG_BUILD_LOG=y

# Kernel BTF, needed by honk
CONFIG_KERNEL_DEBUG_INFO=y
# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set
CONFIG_KERNEL_DEBUG_INFO_BTF=y
CONFIG_KERNEL_DEBUG_INFO_BTF_MODULES=y
CONFIG_KERNEL_MODULE_ALLOW_BTF_MISMATCH=y

# LuCI
CONFIG_PACKAGE_luci-ssl-openssl=y
CONFIG_PACKAGE_luci-compat=y
CONFIG_PACKAGE_luci-lib-ipkg=y
CONFIG_PACKAGE_luci-i18n-base-zh-cn=y
CONFIG_PACKAGE_luci-theme-bootstrap=y
# CONFIG_PACKAGE_luci-theme-design is not set
# CONFIG_PACKAGE_luci-theme-argon is not set
# CONFIG_PACKAGE_luci-theme-winbox is not set
# CONFIG_PACKAGE_cpufreq is not set
# CONFIG_PACKAGE_luci-app-cpufreq is not set
# CONFIG_PACKAGE_luci-i18n-cpufreq-zh-cn is not set

# Theme and dashboard
CONFIG_PACKAGE_luci-theme-vantage=y
CONFIG_PACKAGE_luci-i18n-vantage-theme-zh-cn=y
CONFIG_PACKAGE_luci-app-vantage=y
CONFIG_PACKAGE_luci-i18n-vantage-zh-cn=y

# ZWRT apps
CONFIG_PACKAGE_luci-app-zte-iptv=y
CONFIG_PACKAGE_luci-i18n-zte-iptv-zh-cn=y
CONFIG_PACKAGE_luci-app-prism=y
CONFIG_PACKAGE_luci-app-flowproxy=y
CONFIG_PACKAGE_luci-app-ddns=y
CONFIG_PACKAGE_luci-i18n-ddns-zh-cn=y
CONFIG_PACKAGE_ddns-scripts-services=y
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-i18n-upnp-zh-cn=y
CONFIG_PACKAGE_luci-app-wol=y
CONFIG_PACKAGE_luci-i18n-wol-zh-cn=y
CONFIG_PACKAGE_luci-app-zte-audit=y
CONFIG_PACKAGE_luci-app-lumen=y

# USB storage and sharing (ext4, exFAT, NTFS, FAT32)
CONFIG_PACKAGE_luci-app-diskman=y
CONFIG_PACKAGE_luci-i18n-diskman-zh-cn=y
# CONFIG_PACKAGE_luci-app-diskman_INCLUDE_btrfs_progs is not set
CONFIG_PACKAGE_luci-app-samba4=y
CONFIG_PACKAGE_luci-i18n-samba4-zh-cn=y
CONFIG_PACKAGE_autosamba=y
CONFIG_PACKAGE_luci-app-vsftpd=y
CONFIG_PACKAGE_luci-i18n-vsftpd-zh-cn=y
CONFIG_PACKAGE_vsftpd=y
CONFIG_PACKAGE_automount=y
CONFIG_PACKAGE_kmod-usb-storage=y
CONFIG_PACKAGE_kmod-usb-storage-extras=y
CONFIG_PACKAGE_kmod-usb-storage-uas=y
CONFIG_PACKAGE_kmod-fs-ext4=y
CONFIG_PACKAGE_kmod-fs-exfat=y
CONFIG_PACKAGE_kmod-fs-ntfs3=y
CONFIG_PACKAGE_kmod-fs-vfat=y

# Proxy
CONFIG_PACKAGE_honk=y
CONFIG_PACKAGE_luci-app-honk=y
CONFIG_PACKAGE_luci-lib-daeuniverse=y
CONFIG_PACKAGE_luci-i18n-daeuniverse-zh-cn=y
CONFIG_PACKAGE_vmlinux-btf-builtin=y

# DNS
CONFIG_PACKAGE_adguardhome=y
CONFIG_PACKAGE_luci-app-adguardhome=y

# Memory and diagnostics
CONFIG_PACKAGE_zram-swap=y
CONFIG_PACKAGE_kmod-zram=y
CONFIG_PACKAGE_kmod-inet-diag=y
CONFIG_PACKAGE_kmod-tcp-bbr=y
CONFIG_PACKAGE_ucode-mod-socket=y
CONFIG_PACKAGE_ss=y

# Command line tools
CONFIG_PACKAGE_bash=y
CONFIG_PACKAGE_unzip=y
CONFIG_PACKAGE_coreutils-timeout=y
CONFIG_PACKAGE_curl=y
CONFIG_PACKAGE_htop=y
CONFIG_PACKAGE_iperf3=y
CONFIG_PACKAGE_openssh-sftp-server=y
CONFIG_PACKAGE_nano=y
CONFIG_PACKAGE_lsblk=y
CONFIG_PACKAGE_blkid=y
EOF
cp .config.requested .config
run_quiet 3 make defconfig || die "make defconfig failed"
[ -s tmp/.packagedeps ] || die "the build system did not produce its dependency table (tmp/.packagedeps)"

cat > "$OUT_DIR/forbidden-packages.txt" <<'EOF'
luci-theme-design
luci-theme-argon
luci-app-argon-config
luci-theme-winbox
luci-theme-winbox-legacy
luci-theme-winbox-addon-zwrt
luci-theme-winbox-addon-lede
luci-app-filetransfer
luci-app-cifs-mount
kmod-fs-cifs
luci-app-fwupdate
luci-app-ttyd
ttyd
luci-app-usteer
usteer
luci-app-ramfree
luci-app-vlmcsd
vlmcsd
luci-app-openvpn-server
openvpn-openssl
openvpn-easy-rsa
cpufreq
luci-app-cpufreq
luci-i18n-cpufreq-zh-cn
python3
libpython3
btrfs-progs
kmod-fs-btrfs
smartd-mail
python3-smbus
msmtp
nail
EOF
python3 - "$OUT_DIR" <<'PY'
import re, sys
from pathlib import Path

out = Path(sys.argv[1])

NAME = r"CONFIG_[A-Za-z0-9_.\-]+"  # package names keep their hyphens and dots

def parse(path):
    res = {}
    for line in Path(path).read_text().splitlines():
        m = re.match(rf"^({NAME})=(y|m)$", line)
        if m:
            res[m.group(1)] = m.group(2)
            continue
        m = re.match(rf"^# ({NAME}) is not set$", line)
        if m:
            res[m.group(1)] = "n"
            continue
        m = re.match(rf"^({NAME})=(\d+)$", line)  # the only numeric setting that is requested
        if m:
            res[m.group(1)] = m.group(2)
    return res

def sym(name):
    return "CONFIG_PACKAGE_" + name

req, res = parse(".config.requested"), parse(".config")
want = [k for k, v in req.items() if v in ("y", "m")]
off = [k for k, v in req.items() if v == "n"]
forbidden = (out / "forbidden-packages.txt").read_text().split()
dropped = [k[15:] for k in want if res.get(k) not in ("y", "m")]
forced = [k[15:] for k in off if res.get(k, "n") != "n"]
present = [n for n in forbidden if res.get(sym(n), "n") != "n"]
selected = sorted(k[15:] for k, v in res.items() if k.startswith("CONFIG_PACKAGE_") and v in ("y", "m"))
print(f"    requested on: {len(want)}   resolved on: {len(want) - len(dropped)}   "
      f"requested off: {len(off)}   stayed off: {len(off) - len(forced)}")
print(f"    packages selected after resolution: {len(selected)}")
problems = []
if dropped:
    problems.append("requested but not in the image (the build system dropped them): " + ", ".join(dropped))
if forced:
    problems.append("asked off but still on: " + ", ".join(forced))
if present:
    problems.append("packages that must not be in the image are on: " + ", ".join(present))
for k in ("CONFIG_KERNEL_DEBUG_INFO", "CONFIG_KERNEL_DEBUG_INFO_BTF", "CONFIG_KERNEL_DEBUG_INFO_BTF_MODULES",
          "CONFIG_KERNEL_MODULE_ALLOW_BTF_MISMATCH", "CONFIG_CCACHE", "CONFIG_BUILD_LOG"):
    print(f"    {k[7:]} = {res.get(k, 'absent')}")
    if res.get(k, "") in ("", "n"):
        problems.append(f"{k} did not resolve as requested")
block = res.get("CONFIG_TARGET_SQUASHFS_BLOCK_SIZE", "absent")
print(f"    TARGET_SQUASHFS_BLOCK_SIZE = {block}")
if block != req.get("CONFIG_TARGET_SQUASHFS_BLOCK_SIZE"):
    problems.append(f"CONFIG_TARGET_SQUASHFS_BLOCK_SIZE is {block}, requested {req.get('CONFIG_TARGET_SQUASHFS_BLOCK_SIZE')}")
if res.get("CONFIG_KERNEL_DEBUG_INFO_REDUCED", "n") != "n":
    problems.append("CONFIG_KERNEL_DEBUG_INFO_REDUCED is on; honk needs full debug info for BTF")
(out / "packages-selected.txt").write_text("\n".join(selected) + "\n")
(out / "build-config.txt").write_text(Path(".config").read_text())
if problems:
    print()
    for p in problems:
        print("    PROBLEM:", p)
    sys.exit(1)
PY

# Which packages the build will compile, straight from the build system's dependency table.
python3 - "$OUT_DIR" <<'PY'
import re, sys
from pathlib import Path

out = Path(sys.argv[1])
cfg = {}
for line in Path(".config").read_text().splitlines():
    m = re.match(r"^(CONFIG_[A-Za-z0-9_.\-]+)=y$", line)
    if m:
        cfg[m.group(1)] = "y"

def split_top(s):
    """Split on the commas that are not inside parentheses."""
    parts, cur, depth = [], [], 0
    for ch in s:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    parts.append("".join(cur))
    return parts

def close_paren(s, i):
    """Index of the ')' that closes the '(' at s[i + 1] of a '$(' starting at s[i]."""
    depth = 0
    for k in range(i, len(s)):
        if s[k] == "(":
            depth += 1
        elif s[k] == ")":
            depth -= 1
            if depth == 0:
                return k
    raise SystemExit(f"unbalanced parentheses in build dependency: {s}")

def value(expr):
    """String value of a make condition: $(CONFIG_X) gives y or nothing; and/or/not combine."""
    res, i = [], 0
    while i < len(expr):
        if expr.startswith("$(", i):
            j = close_paren(expr, i)
            inner = expr[i + 2:j]
            if re.fullmatch(r"CONFIG_[^\s()$]+", inner):
                res.append("y" if cfg.get(inner, "n") == "y" else "")
            elif inner.startswith("and "):
                res.append("y" if all(value(p) for p in split_top(inner[4:])) else "")
            elif inner.startswith("or "):
                res.append("y" if any(value(p) for p in split_top(inner[3:])) else "")
            elif inner.startswith("not "):
                res.append("y" if not value(inner[4:]) else "")
            else:
                raise SystemExit(f"cannot read build condition: {expr}")
            i = j + 1
        elif expr[i] in " \t":
            i += 1
        else:
            res.append(expr[i])
            i += 1
    return "".join(res)

def truth(expr):
    v = value(expr)
    if v not in ("", "y"):
        raise SystemExit(f"cannot read build condition: {expr} (value {v!r})")
    return v == "y"

def evaluate(s):
    """Replace $(if <condition>,a[,b]) with what the resolved configuration says."""
    res, i = [], 0
    while True:
        j = s.find("$(if ", i)
        if j < 0:
            res.append(s[i:])
            return "".join(res)
        res.append(s[i:j])
        q, depth, parts, cur = j + len("$(if "), 1, [], []  # the first part is the condition
        while q < len(s) and depth > 0:
            if s.startswith("$(", q):
                depth += 1
                cur.append("$(")
                q += 2
            elif s[q] == ")":
                depth -= 1
                if depth:
                    cur.append(")")
                q += 1
            elif s[q] == "," and depth == 1:
                parts.append("".join(cur))
                cur = []
                q += 1
            else:
                cur.append(s[q])
                q += 1
        parts.append("".join(cur))
        chosen = parts[1] if truth(parts[0]) else (parts[2] if len(parts) > 2 else "")
        res.append(evaluate(chosen))
        i = q + 1

deps, selected = {}, set()
for line in Path("tmp/.packagedeps").read_text().splitlines():
    m = re.match(r"^package-\$\(CONFIG_([^\s)]+)\) \+= (.+)$", line)
    if m:
        if cfg.get("CONFIG_" + m.group(1)) == "y":
            selected.add(m.group(2).strip())
        continue
    m = re.match(r"^\$\(curdir\)/(.+)/compile \+= (.+)$", line)
    if m:
        for token in evaluate(m.group(2)).split("$(curdir)/")[1:]:  # tokens may not be separated by spaces
            token = token.strip()
            if token.endswith("/host/compile"):     # host-side build tool, e.g. perl/host
                path = token[:-len("/compile")]
            elif token.endswith("/compile"):
                path = token[:-len("/compile")]
            else:
                raise SystemExit(f"cannot read build dependency token: {token}")
            if path != "libs/toolchain":
                deps.setdefault(m.group(1), set()).add(path)

seen, queue = [], sorted(selected)
while queue:
    u = queue.pop()
    if u in seen:
        continue
    seen.append(u)
    queue.extend(deps.get(u, ()))
units = sorted(seen)
hosts = [u for u in units if u.endswith("/host")]
(out / "compile-units.txt").write_text("\n".join(units) + "\n")
print(f"    will compile: {len(units) - len(hosts)} target packages and {len(hosts)} host packages (list in compile-units.txt)")
# Only target packages count here: host-side tools (python3/host is needed by Samba) are fine.
heavy_names = {"python3", "python-setuptools", "msmtp", "nail", "node", "node-native", "bluez", "libbluetooth", "glib2"}
heavy = [u for u in units if not u.endswith("/host") and u.rsplit("/", 1)[-1] in heavy_names]
if heavy:
    print("    PROBLEM: the build would still compile " + ", ".join(heavy))
    sys.exit(1)
PY
phase_done 5

# ---- 6: build -------------------------------------------------------------------------
run_phase 6 "build: download sources, toolchain, kernel with BTF, packages, image"
rm -f "$ZWRT_OUT"/*g7615av5*
mkdir -p .ccache
if command -v ccache >/dev/null 2>&1; then
  CCACHE_DIR="$SRC/.ccache" ccache -M 5G 2>/dev/null | head -n 1 || true
fi

attempt=0
until run_quiet 12 make download -j"$JOBS"; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 3 ] || die "downloading the sources failed three times (network problem, or a source address that no longer exists)"
  info "download attempt $attempt failed, trying again in 20 s"
  sleep 20
done
info "sources downloaded: $(ls dl | wc -l) files, $(du -sh dl | cut -f1)"

# BootWeb support: sysupgrade on the unified UBI layout, a writable "middle" partition in the
# device tree, and the zte-boot userland tool. Builds the toolchain first when there is none.
rc=0
bash "$TOOLKIT_DIR/scripts/apply_bootweb_support.sh" --with-userland "$SRC" 2>&1 | stdbuf -oL tr '\r' '\n' || rc=${PIPESTATUS[0]}
[ "$rc" -eq 0 ] || die "the BootWeb support step failed (exit $rc); see the output above"
[ -x files/usr/sbin/zte-boot ] || die "zte-boot was not built into the overlay"
[ -L files/usr/sbin/zx_bootweb_ctl ] || die "the zx_bootweb_ctl link is missing"
grep -q 'zte_find_ubi_vol "$(zte_find_ubi "$ubi")" kernel' target/linux/zte/base-files/lib/upgrade/platform.sh \
  || die "the BootWeb branch is not in platform.sh"
DTS=target/linux/zte/files/arch/arm64/boot/dts/zte/zx279133-zte-g7615av5.dts
grep -q 'label = "middle"' "$DTS" || die "partition middle not found in the device tree source"
if grep -A3 'label = "middle"' "$DTS" | grep -q 'read-only'; then die "the middle partition is still read-only in the device tree source"; fi
info "toolchain: $(ls -d staging_dir/toolchain-* | head -n1 | sed 's#.*/##')"

make_step target/linux/compile "compiling the kernel (with BTF)" || die "kernel compile failed; see the diagnostics below"
kimg="$(find build_dir -path '*linux-zte_zx279133/linux-*/arch/arm64/boot/Image' -type f | head -n1 || true)"
[ -n "$kimg" ] && [ -s "$kimg" ] || die "kernel image not found after target/linux/compile"
info "kernel image: $(stat -c %s "$kimg") bytes, about $(gzip -c "$kimg" | wc -c) bytes gzipped, before the device tree is added (limit for the finished kernel entry: $KERNEL_LIMIT)"

make_step "" "compiling the packages and the image" || die "the package or image build failed; see the diagnostics below"
phase_done 6

# ---- 7: verify and collect ------------------------------------------------------------
run_phase 7 "verify the image and collect the results"
CURRENT_TARGET="__none__"
img="$(find "$ZWRT_OUT" -maxdepth 1 -name '*g7615av5*squashfs-sysupgrade.bin' | head -n1 || true)"
man="$(find "$ZWRT_OUT" -maxdepth 1 -name '*g7615av5*.manifest' | head -n1 || true)"
[ -n "$img" ] && [ -n "$man" ] || die "no sysupgrade image or manifest in $ZWRT_OUT"
mkdir -p "$DIAG_DIR"
# The results are copied first: nothing below may be the reason why a finished image is lost.
rm -f "$OUT_DIR"/zwrt-g7615av5-selfmaint-* "$OUT_DIR/SHA256SUMS"
cp "$img" "$OUT_DIR/zwrt-g7615av5-selfmaint-squashfs-sysupgrade-$SHORT_SHA.bin"
cp "$man" "$OUT_DIR/zwrt-g7615av5-selfmaint-$SHORT_SHA.manifest"
( cd "$OUT_DIR" && sha256sum zwrt-g7615av5-selfmaint-* > SHA256SUMS )
fatal=""      # the image must not be flashed
findings=""   # to look at before flashing, not a reason to fail the build

tar -tvf "$img" > "$DIAG_DIR/sysupgrade-tar-listing.txt"
kdir="$(awk '$NF ~ /\/kernel$/ {print $NF; exit}' "$DIAG_DIR/sysupgrade-tar-listing.txt" | sed 's#/kernel$##')"
ksize="$(awk '$NF ~ /\/kernel$/ {print $3; exit}' "$DIAG_DIR/sysupgrade-tar-listing.txt")"
rsize="$(awk '$NF ~ /\/root$/ {print $3; exit}' "$DIAG_DIR/sysupgrade-tar-listing.txt")"
[ -n "$ksize" ] && [ -n "$rsize" ] && [ -n "$kdir" ] || die "the sysupgrade image does not have the expected kernel and root entries"
info "sysupgrade image: kernel $ksize bytes, root filesystem $rsize bytes, whole image $(stat -c %s "$img") bytes"
[ "$ksize" -le "$KERNEL_LIMIT" ] || fatal="$fatal\n    kernel entry is $ksize bytes, above the limit of $KERNEL_LIMIT"

# The writable space is what is left of the unified UBI area of this board (about 1436 erase
# blocks) after the kernel and root filesystem volumes are recreated at their new sizes.
leb=129024
kblocks=$(( (ksize + leb - 1) / leb + 2 ))
rblocks=$(( (rsize + leb - 1) / leb + 4 ))
free_mb=$(( (1436 - kblocks - rblocks) * 126 / 1024 ))
info "estimate for this board: kernel volume $kblocks blocks, root filesystem volume $rblocks blocks, writable overlay about $free_mb MiB"
[ "$free_mb" -ge 48 ] || findings="$findings\n    writable overlay would shrink to about $free_mb MiB"

# Kernel BTF: without it honk cannot start.
VMLINUX="$(find build_dir/target-*/linux-zte_zx279133/linux-* -maxdepth 1 -name vmlinux -print -quit)"
if [ -z "$VMLINUX" ] || ! readelf -S "$VMLINUX" | grep -q '\.BTF'; then
  fatal="$fatal\n    vmlinux has no .BTF section: honk would not start"
fi
grep -q '^CONFIG_DEBUG_INFO_BTF=y$' "$(dirname "$VMLINUX")/.config" 2>/dev/null \
  || fatal="$fatal\n    the kernel configuration does not have CONFIG_DEBUG_INFO_BTF=y"
grep -q '^CONFIG_KERNEL_DEBUG_INFO_BTF=y$' .config || fatal="$fatal\n    CONFIG_KERNEL_DEBUG_INFO_BTF is not in .config"
info "kernel BTF: checked"

# Package manifest against the request and the exclusion list.
in_manifest() {  # $1 = package name, exactly as the manifest spells it
  local name; name="$(printf '%s' "$1" | sed 's/[][\.*^$+?{}|()]/\\&/g')"
  grep -qE "^$name - " "$man"
}
for p in $(grep -E '^CONFIG_PACKAGE_[A-Za-z0-9_.-]+=y$' .config.requested | sed 's/^CONFIG_PACKAGE_//; s/=y$//'); do
  in_manifest "$p" || fatal="$fatal\n    requested but missing from the image: $p"
done
while read -r p; do
  [ -n "$p" ] || continue
  if in_manifest "$p"; then fatal="$fatal\n    must not be in the image: $p"; fi
done < "$OUT_DIR/forbidden-packages.txt"
for p in miniupnpd-nftables samba4-server ntfs3-mount autosamba smartmontools etherwake v2ray-geoip v2ray-geosite; do
  in_manifest "$p" || fatal="$fatal\n    expected package missing from the image: $p"
done
info "manifest: $(wc -l < "$man") packages checked against the request and the exclusion list"

# Files inside the root filesystem.
UNSQ="$SRC/staging_dir/host/bin/unsquashfs4"
[ -x "$UNSQ" ] || die "unsquashfs4 was not built"
tar -xOf "$img" "$kdir/root" > "$TMP/root.squashfs"
"$UNSQ" -ll -d '' "$TMP/root.squashfs" 2>/dev/null \
  | awk '{ m = $1; p = $NF; sub(/^squashfs-root/, "", p); if (p !~ /^\//) p = "/" p; print m, p }' > "$TMP/root.listing"
[ -s "$TMP/root.listing" ] || die "could not list the root filesystem"
cp "$TMP/root.listing" "$DIAG_DIR/rootfs-listing.txt"
root_mode() { awk -v p="$1" '$2 == p { print $1; exit }' "$TMP/root.listing"; }
root_cat() { "$UNSQ" -cat -d '' "$TMP/root.squashfs" "${1#/}" 2>/dev/null || true; }
must_exist() {  # $1 = start of the expected mode, $2 = path
  local m; m="$(root_mode "$2")"
  case "$m" in
    "$1"*) ;;
    "") findings="$findings\n    not in the root filesystem: $2" ;;
    *) findings="$findings\n    $2 has mode $m in the image" ;;
  esac
}
must_be_absent() {
  [ -z "$(root_mode "$2")" ] || findings="$findings\n    still in the root filesystem: $2"
  if grep -qE "^[^ ]+ $2(/| -> )" "$TMP/root.listing"; then findings="$findings\n    still in the root filesystem: $2/"; fi
  return 0
}
must_exist "-rwx" /etc/uci-defaults/95-zwrt-g7615av5-tuning
must_exist "-rwx" /etc/uci-defaults/96-zwrt-theme-fallback
must_exist "-rwx" /etc/uci-defaults/90-honk-autostart
must_exist "-rw-" /usr/share/nftables.d/chain-post/raw_prerouting/20-lan-multicast-notrack.nft
must_exist "-rwx" /usr/sbin/zte-boot
must_exist "-rwx" /usr/bin/honk-core
must_exist "-rw-" /etc/config/honk
must_exist "-rwx" /etc/init.d/honk
must_exist "-rwx" /usr/bin/AdGuardHome
must_exist "-rw-" /etc/config/adguardhome
must_exist "-rwx" /etc/uci-defaults/adguardhome
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-adguardhome.json
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-honk.json
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-upnp.json
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-wol.json
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-ddns.json
must_exist "-rw-" /usr/share/luci/menu.d/luci-app-samba4.json
must_exist "drwx" /www/luci-static/vantage
must_exist "drwx" /www/luci-static/bootstrap
must_exist "-rwx" /etc/init.d/miniupnpd
must_exist "-rwx" /etc/init.d/samba4
must_exist "-rwx" /etc/init.d/vsftpd
must_exist "-rwx" /etc/init.d/ddns
for u in package/vantage/*/etc/uci-defaults/* package/vantage/*/root/etc/uci-defaults/* \
  package/daeuniverse/*/etc/uci-defaults/* package/daeuniverse/*/root/etc/uci-defaults/*; do
  [ -f "$u" ] || continue
  must_exist "-rwx" "/etc/uci-defaults/$(basename "$u")"
done
# The staged honk-core was checked against the pinned release archive in phase 3.
[ "$(root_cat /usr/bin/honk-core | sha256sum | cut -d' ' -f1)" = "$(sha256sum package/daeuniverse/honk/src/honk-core | cut -d' ' -f1)" ] \
  || findings="$findings\n    /usr/bin/honk-core in the image is not the official release binary"
grep -q 'zx_bootweb_ctl -> zte-boot' "$TMP/root.listing" || findings="$findings\n    /usr/sbin/zx_bootweb_ctl does not point to zte-boot"
# Without this branch a later sysupgrade (and the way back) would not work from this firmware.
root_cat /lib/upgrade/platform.sh > "$TMP/platform.sh"
grep -q 'zte_find_ubi_vol "$(zte_find_ubi "$ubi")" kernel' "$TMP/platform.sh" \
  || fatal="$fatal\n    platform.sh in the image has no BootWeb branch: no online sysupgrade from this firmware"
for a in cifs-mount ttyd usteer ramfree vlmcsd fwupdate cpufreq; do
  must_be_absent "/usr/share/luci/menu.d/luci-app-$a.json"
done
must_be_absent /etc/uci-defaults/98-zwrt-fttr-master
must_be_absent /www/luci-static/design
must_be_absent /www/luci-static/argon
must_be_absent /www/luci-static/winbox
must_be_absent /www/luci-static/resources/winbox
must_be_absent /etc/init.d/ttyd
must_be_absent /usr/sbin/ttyd
must_be_absent /usr/sbin/usteer
must_be_absent /usr/sbin/vlmcsd
must_be_absent /usr/sbin/openvpn
must_be_absent /usr/bin/python3
must_be_absent /usr/sbin/btrfs
must_be_absent /usr/sbin/smartd
info "root filesystem: $(grep -c . "$TMP/root.listing") entries listed; required and unwanted paths checked"

{
  echo "Verification of the image"
  echo "kernel entry $ksize bytes, root filesystem $rsize bytes, $(wc -l < "$man") packages, writable overlay about $free_mb MiB (estimate)"
  echo
  if [ -n "$fatal" ]; then echo "MUST NOT BE FLASHED:"; printf '%b\n' "$fatal"; else echo "nothing blocks flashing"; fi
  echo
  if [ -n "$findings" ]; then echo "to look at before flashing:"; printf '%b\n' "$findings"; else echo "nothing to look at"; fi
} > "$OUT_DIR/verification.txt"
sed 's/^/    /' "$OUT_DIR/verification.txt"
{
  echo "upstream        fxfall/ZWRT $UPSTREAM_SHA"
  echo "honk packages   daeuniverse/openwrt-packages $HONK_PKGS_SHA"
  echo "honk binary     $HONK_ASSET, sha256 $HONK_SHA256"
  echo "vantage         anothaDev/luci-theme-vantage $VANTAGE_SHA"
  echo "kernel entry    $ksize bytes"
  echo "root filesystem $rsize bytes"
  echo "image           $(stat -c %s "$img") bytes"
  echo "packages        $(wc -l < "$man")"
  echo "writable space  about $free_mb MiB (estimate)"
  echo "built           $(date -u +%Y-%m-%dT%H:%M:%SZ), $(uname -s)-$(uname -m), jobs=$JOBS"
} > "$OUT_DIR/build-summary.txt"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -e "$GITHUB_STEP_SUMMARY" ]; then
  {
    echo '### Build summary'; echo; echo '```'; cat "$OUT_DIR/build-summary.txt"; echo '```'; echo
    echo '```'; cat "$OUT_DIR/verification.txt"; echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
fi
[ -z "${GITHUB_OUTPUT:-}" ] || echo "short_sha=$SHORT_SHA" >> "$GITHUB_OUTPUT"
if [ -n "$fatal" ]; then
  die "the image must not be flashed (see verification.txt)"
fi
[ -z "$findings" ] || info "points to look at before flashing are listed in verification.txt"
step "done"
info "results in $OUT_DIR:"
ls -l "$OUT_DIR" | awk 'NR > 1 { print "    " $5, $9 }'
