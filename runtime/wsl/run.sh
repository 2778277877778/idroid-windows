#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# iDroid guest entry point for the imported WSL2 distribution (or any arm64 Linux
# root that holds the iDroid image's files).
#
# This is the WSL equivalent of /opt/idroid/docker/entrypoint.sh: it checks what
# ikernel cannot run without, prepares the iOS root from the firmware when the root is
# not initialized yet, and then replaces itself with
#
#   ikernel --root <root> --panel-port <port> --refresh <hz> /sbin/launchd
#
# Prerequisites that need native code live in probe.sh (LSE, PAuth prctl, memfd,
# shared futex, seccomp); this script checks the ones a shell can see.
#
#   seccomp: ikernel installs its own BPF filter that returns SECCOMP_RET_TRAP for
#   instructions inside the guest range, and treats any failure as fatal
#   (kernel/signals.cpp:697-711: fatal("no_new_privs"), fatal("seccomp: ...")). That
#   needs a kernel with CONFIG_SECCOMP_FILTER and no outer filter denying
#   prctl(PR_SET_NO_NEW_PRIVS) or seccomp(SECCOMP_SET_MODE_FILTER).
#     - WSL2's default installs no seccomp filter, so it works.
#     - A container under Docker's *default* seccomp profile is the documented
#       counter-example: the project's Dockerfile runs with
#       `--security-opt seccomp=unconfined` for exactly this reason (Dockerfile:11-14).
#   If this script says it is already under a seccomp filter, look there first.
#
# Environment:
#   IDROID_DATA           data root (default /data, as the image's ENV sets it)
#   IDROID_ROOT           iOS root directory (default $IDROID_DATA/root)
#   IDROID_FIRMWARE       firmware directory (default $IDROID_DATA/firmware)
#   IDROID_PANEL_PORT     panel link TCP port (default 27042; 0 disables it)
#   IDROID_REFRESH        panel refresh rate in Hz (default 60)
#   IDROID_DEVICE         product identifier for fwprep (default iPhone14,7)
#   IDROID_IKERNEL        explicit ikernel path (default: /opt/idroid, /usr/local/bin, PATH)
#   IDROID_FWPREP         explicit fwprep path (same search)
#   IDROID_ARGS           extra ikernel options, whitespace separated (e.g. "--log missing")
#   IDROID_LOCAL_IPSW     local *.ipsw to install from (`fwprep install -local-ipsw`)
#   IDROID_KEEP_FIRMWARE  =1 passes -keep to fwprep install
#   IDROID_FORCE_PREP     =1 re-runs fwprep install even when the root looks initialized
#
# Usage:
#   idroid-run [--check] [--root DIR] [--firmware DIR] [--panel-port N] [--refresh HZ]
#              [--device NAME] [--local-ipsw FILE] [--force-prep] [--no-prep]
#              [--] [guest program [args...]]
#
#   --check      check prerequisites and print the plan; prepare nothing, start nothing
#   --no-prep    never run fwprep; fail if the root is not initialized
#   --           everything after this is the guest program and its arguments
#                (default: /sbin/launchd)
#
# Exit codes: 0 ok / --check passed, 2 usage, 3 wrong architecture, 4 missing binary,
#             5 root or firmware problem, 6 kernel filesystem or seccomp problem.

set -euo pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PREFIX="${IDROID_PREFIX:-/opt/idroid}"
DATA_DIR="${IDROID_DATA:-/data}"

ROOT="${IDROID_ROOT:-$DATA_DIR/root}"
FIRMWARE="${IDROID_FIRMWARE:-$DATA_DIR/firmware}"
PANEL_PORT="${IDROID_PANEL_PORT:-27042}"
REFRESH="${IDROID_REFRESH:-60}"
DEVICE="${IDROID_DEVICE:-iPhone14,7}"
IKERNEL="${IDROID_IKERNEL:-}"
FWPREP="${IDROID_FWPREP:-}"
LOCAL_IPSW="${IDROID_LOCAL_IPSW:-}"
FORCE_PREP="${IDROID_FORCE_PREP:-0}"
KEEP_FIRMWARE="${IDROID_KEEP_FIRMWARE:-0}"

MODE="run"                  # run | check
ALLOW_PREP=1
IKERNEL_EXTRA=()            # IDROID_ARGS plus anything after --
GUEST_TARGET="/sbin/launchd"
ROOT_READY=0
ARGV=()

# ------------------------------------------------------------------ presentation

say()  { printf '%s\n' "$*" >&2; }
note() { printf '  %s\n' "$*" >&2; }
warn() { printf 'idroid-run: warning: %s\n' "$*" >&2; }
die()  { local code=$1; shift; printf 'idroid-run: error: %s\n' "$*" >&2; exit "$code"; }
section() { printf '\n== %s\n' "$*" >&2; }

usage() {
  cat >&2 <<'EOF'
idroid-run [--check] [--root DIR] [--firmware DIR] [--panel-port N] [--refresh HZ]
           [--device NAME] [--local-ipsw FILE] [--force-prep] [--no-prep]
           [--] [guest program [args...]]

  --check        check prerequisites and print the plan; prepare and start nothing
  --root DIR         iOS root (default $IDROID_ROOT or /data/root)
  --firmware DIR     firmware directory (default $IDROID_FIRMWARE or /data/firmware)
  --panel-port N     panel link TCP port (default $IDROID_PANEL_PORT or 27042, 0 disables)
  --refresh HZ       panel refresh rate (default $IDROID_REFRESH or 60)
  --device NAME      fwprep product identifier (default $IDROID_DEVICE or iPhone14,7)
  --local-ipsw FILE  install from a local .ipsw instead of a firmware directory
  --force-prep       re-run fwprep install even if the root already looks initialized
  --no-prep          never run fwprep; fail if the root is not initialized
  --                 the guest program and its arguments (default /sbin/launchd)

Environment: IDROID_DATA, IDROID_ROOT, IDROID_FIRMWARE, IDROID_PANEL_PORT, IDROID_REFRESH,
IDROID_DEVICE, IDROID_IKERNEL, IDROID_FWPREP, IDROID_ARGS, IDROID_LOCAL_IPSW,
IDROID_KEEP_FIRMWARE, IDROID_FORCE_PREP.
EOF
}

# ------------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
  case "$1" in
    --check)        MODE="check"; shift ;;
    --root)         [ $# -ge 2 ] || die 2 "--root needs a directory"; ROOT=$2; shift 2 ;;
    --firmware)     [ $# -ge 2 ] || die 2 "--firmware needs a directory"; FIRMWARE=$2; shift 2 ;;
    --panel-port)   [ $# -ge 2 ] || die 2 "--panel-port needs a number"; PANEL_PORT=$2; shift 2 ;;
    --refresh)      [ $# -ge 2 ] || die 2 "--refresh needs a number"; REFRESH=$2; shift 2 ;;
    --device)       [ $# -ge 2 ] || die 2 "--device needs a product identifier"; DEVICE=$2; shift 2 ;;
    --local-ipsw)   [ $# -ge 2 ] || die 2 "--local-ipsw needs a file"; LOCAL_IPSW=$2; shift 2 ;;
    --force-prep)   FORCE_PREP=1; shift ;;
    --no-prep)      ALLOW_PREP=0; shift ;;
    -h|--help)      usage; exit 0 ;;
    --)
      shift
      if [ $# -gt 0 ]; then
        GUEST_TARGET=$1
        shift
      fi
      if [ $# -gt 0 ]; then
        IKERNEL_EXTRA+=("$@")
      fi
      break ;;
    -*)             die 2 "unknown option: $1 (see --help)" ;;
    *)              die 2 "unexpected argument: $1 (put the guest program after --)" ;;
  esac
done

if [ -n "${IDROID_ARGS:-}" ]; then
  # Word-split on purpose: the image's entrypoint does the same with ${IDROID_ARGS:-}.
  set -f
  # shellcheck disable=SC2206
  IDROID_ARGS_ARRAY=(${IDROID_ARGS})
  set +f
  IKERNEL_EXTRA=("${IDROID_ARGS_ARRAY[@]}" ${IKERNEL_EXTRA[@]+"${IKERNEL_EXTRA[@]}"})
fi

case "$PANEL_PORT" in
  ''|*[!0-9]*) die 2 "--panel-port must be a number, got '$PANEL_PORT'" ;;
esac
case "$REFRESH" in
  ''|*[!0-9]*) die 2 "--refresh must be a number, got '$REFRESH'" ;;
esac

# ------------------------------------------------------------------ architecture

check_arch() {
  section "architecture"
  local machine
  machine="$(uname -m)"
  case "$machine" in
    aarch64|arm64)
      note "uname -m: $machine (native arm64: no instruction translation)" ;;
    x86_64|amd64|i?86)
      die 3 "uname -m reports $machine, not aarch64. The iDroid image and ikernel are arm64
  binaries; WSL2 on x64 Windows is x86_64 and cannot run them without qemu-user, which
  breaks the svc/seccomp model (docs/PORTING_AUDIT.md section 1.6). On x64 Windows the
  supported runtime is QEMU full-system emulation; on ARM64 Windows the imported
  distribution is arm64 and this check passes." ;;
    *)
      die 3 "unexpected machine type '$machine'; iDroid needs aarch64" ;;
  esac
  local release major minor
  release="$(uname -r)"
  note "kernel: $release"
  major=$(printf '%s' "$release" | sed -n 's/^\([0-9][0-9]*\)\..*/\1/p')
  minor=$(printf '%s' "$release" | sed -n 's/^[0-9][0-9]*\.\([0-9][0-9]*\).*/\1/p')
  if [ -n "${major:-}" ] && [ -n "${minor:-}" ]; then
    if [ "$major" -lt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -lt 13 ]; }; then
      if [ "$major" -eq 5 ] && [ "$minor" -eq 10 ]; then
        warn "kernel $release is 5.10: PR_PAC_SET_ENABLED_KEYS needs the GKI backport
  (probe.sh checks the prctl itself); 5.13+, or a 5.10 carrying that backport, is required."
      else
        warn "kernel $release predates 5.13, which introduced PR_PAC_SET_ENABLED_KEYS.
  If this CPU has pointer authentication, ikernel refuses to start (probe.sh confirms)."
      fi
    fi
  fi
  local page
  if page=$(getconf PAGESIZE 2>/dev/null); then
    note "page size: $page"
    if [ "$page" != "4096" ]; then
      warn "host page size is $page, not 4096. iOS assumes 16 KiB pages while ikernel's
  guest mapping targets a 4 KiB host; that combination is untested (PORTING_AUDIT.md 8.3)."
    fi
  fi
}

# ------------------------------------------------------ kernel filesystems, seccomp

ensure_kernel_filesystems() {
  section "kernel filesystems"
  local problems=0
  if [ ! -r /proc/self/status ]; then
    note "/proc is not mounted; trying to mount it"
    if mount -t proc proc /proc 2>/dev/null; then
      note "/proc mounted"
    else
      warn "cannot mount /proc (needs root and a usable mount namespace)"
      problems=$((problems + 1))
    fi
  else
    note "/proc: mounted"
  fi
  if [ ! -d /sys/kernel ]; then
    note "/sys is not mounted; trying to mount it"
    if mount -t sysfs sysfs /sys 2>/dev/null; then
      note "/sys mounted"
    else
      warn "cannot mount /sys (ikernel does not need it, but tooling does)"
    fi
  else
    note "/sys: mounted"
  fi
  if [ ! -e /dev/null ]; then
    note "/dev is not populated; trying devtmpfs"
    mkdir -p /dev
    if ! mount -t devtmpfs devtmpfs /dev 2>/dev/null; then
      warn "cannot mount devtmpfs; creating the nodes a boot needs by hand"
      [ -e /dev/null ]    || { mknod -m 666 /dev/null c 1 3 2>/dev/null || problems=$((problems + 1)); }
      [ -e /dev/zero ]    || mknod -m 666 /dev/zero c 1 5 2>/dev/null || true
      [ -e /dev/random ]  || mknod -m 666 /dev/random c 1 8 2>/dev/null || true
      [ -e /dev/urandom ] || mknod -m 666 /dev/urandom c 1 9 2>/dev/null || true
      [ -e /dev/tty ]     || mknod -m 666 /dev/tty c 5 0 2>/dev/null || true
    fi
  fi
  if [ -e /dev/null ]; then
    note "/dev: populated"
  else
    warn "/dev/null is still missing; the guest cannot run without it"
    problems=$((problems + 1))
  fi
  if [ ! -d /dev/pts ] || [ ! -e /dev/ptmx ]; then
    mkdir -p /dev/pts
    mount -t devpts devpts /dev/pts 2>/dev/null || warn "cannot mount /dev/pts (no PTYs; most boot paths do not need one)"
  fi
  mkdir -p /dev/shm 2>/dev/null || true
  mkdir -p "$DATA_DIR" 2>/dev/null || warn "cannot create $DATA_DIR"
  [ "$problems" -eq 0 ] || die 6 "the kernel did not provide the filesystems ikernel needs; see above"
}

check_seccomp() {
  section "seccomp (ikernel installs its own filter; failure is fatal)"
  local actions="/proc/sys/kernel/seccomp/actions_avail"
  if [ -r "$actions" ]; then
    local available
    available="$(cat "$actions" 2>/dev/null || true)"
    note "actions_avail: $available"
    case "$available" in
      *trap*) note "SECCOMP_RET_TRAP supported (what ikernel needs for guest svc)" ;;
      *) warn "the kernel does not list the 'trap' seccomp action; SIGSYS delivery for
  guest svc instructions may not work, and ikernel's install_seccomp() would fail." ;;
    esac
  else
    warn "$actions is missing; this kernel may have seccomp disabled. ikernel's
  install_seccomp() treats that as fatal."
  fi
  local seccomp_field
  seccomp_field="$(sed -n 's/^Seccomp:[[:space:]]*//p' /proc/self/status 2>/dev/null || true)"
  case "${seccomp_field:-}" in
    ""|0|"0 (mode: none)"|"0 (mode: disabled)")
      note "no seccomp filter on this shell (Seccomp: ${seccomp_field:-unknown})" ;;
    *)
      warn "this shell is ALREADY under a seccomp filter (Seccomp: $seccomp_field).
  ikernel installs a second filter and treats failure as fatal. WSL2 installs none;
  Docker's default profile does, which is why the project's Dockerfile uses
  --security-opt seccomp=unconfined (Dockerfile:11-14)." ;;
  esac
}

# --------------------------------------------------------------------- binaries

find_binary() {
  local name=$1 candidate
  for candidate in "$PREFIX/$name" "/usr/local/bin/$name" "$SELF_DIR/$name"; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  if candidate=$(command -v "$name" 2>/dev/null); then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

locate_binaries() {
  section "binaries"
  if [ -z "$IKERNEL" ]; then
    IKERNEL=$(find_binary ikernel) || die 4 "ikernel not found. Looked in $PREFIX/ikernel,
  /usr/local/bin/ikernel and PATH. The iDroid image installs it at /usr/local/bin/ikernel;
  re-import the rootfs produced by runtime/wsl/extract-oci.py, or set IDROID_IKERNEL."
  fi
  [ -x "$IKERNEL" ] || die 4 "ikernel at $IKERNEL is not executable"
  note "ikernel: $IKERNEL ($(wc -c <"$IKERNEL" | tr -d ' ') bytes)"
  if [ -z "$FWPREP" ]; then
    if ! FWPREP=$(find_binary fwprep); then
      FWPREP=""
      warn "fwprep not found; this script cannot prepare firmware"
    fi
  fi
  [ -z "$FWPREP" ] || note "fwprep:  $FWPREP"
}

# ----------------------------------------------------------------------- rootfs

root_initialized() {
  [ -f "$ROOT/.system-volume" ] && [ -f "$ROOT/private/var/.data-volume" ]
}

describe_root() {
  if [ -d "$ROOT" ]; then
    note "root: $ROOT ($(du -s -m "$ROOT" 2>/dev/null | cut -f1 || echo '?') MiB; a prepared root is about 28 GiB)"
  else
    note "root: $ROOT (absent; a prepared root is about 28 GiB)"
  fi
}

nearest_existing() {
  local path=$1
  while [ -n "$path" ] && [ ! -d "$path" ]; do
    local parent
    parent=$(dirname -- "$path")
    [ "$parent" = "$path" ] && break
    path=$parent
  done
  printf '%s\n' "${path:-/}"
}

check_space() {
  local path need what avail
  path=$(nearest_existing "$1"); need=$2; what=$3
  avail=$(df -Pk "$path" 2>/dev/null | awk 'NR==2 {print int($4/1048576)}')
  if [ -z "${avail:-}" ]; then
    warn "cannot read free space for $path"
    return 0
  fi
  if [ "$avail" -lt "$need" ]; then
    die 5 "not enough free space for $what under $path: ${avail} GiB available, about ${need} GiB
  needed. The firmware is ~11 GB and an unpacked root ~28 GB; PORTING_AUDIT.md section 6
  lists >= 50 GB as a hard prerequisite."
  fi
  note "free space under $path: ${avail} GiB (about ${need} GiB needed for $what)"
}

firmware_present() {
  [ -d "$FIRMWARE" ] || return 1
  [ -n "$(ls -A "$FIRMWARE" 2>/dev/null || true)" ]
}

install_optional_guest_components() {
  # Mirrors docker/entrypoint.sh: optional components are used only when present.
  local guest="$PREFIX/guest"
  local refreshed=0
  [ -d "$guest" ] || return 0
  section "optional guest components"
  if [ -f "$guest/idroid-dns" ]; then
    mkdir -p "$ROOT/usr/libexec"
    cp -f "$guest/idroid-dns" "$ROOT/usr/libexec/idroid-dns"
    chmod 755 "$ROOT/usr/libexec/idroid-dns"
    note "installed usr/libexec/idroid-dns"
    refreshed=1
  fi
  if [ -f "$guest/idroid-installd" ]; then
    mkdir -p "$ROOT/usr/libexec"
    cp -f "$guest/idroid-installd" "$ROOT/usr/libexec/idroid-installd"
    chmod 755 "$ROOT/usr/libexec/idroid-installd"
    note "installed usr/libexec/idroid-installd"
    refreshed=1
  fi
  local hal="$guest/iDroidAudio.driver"
  if [ -e "$hal/iDroidAudio" ] && [ -e "$hal/Info.plist" ]; then
    local dest="$ROOT/Library/Audio/Plug-Ins/HAL/iDroidAudio.driver"
    mkdir -p "$dest"
    cp -f "$hal/iDroidAudio" "$dest/iDroidAudio"
    cp -f "$hal/Info.plist" "$dest/Info.plist"
    chmod 755 "$dest/iDroidAudio"
    chmod 644 "$dest/Info.plist"
    note "installed Library/Audio/Plug-Ins/HAL/iDroidAudio.driver"
    refreshed=1
  fi
  if [ "$refreshed" = 1 ] && [ -n "$FWPREP" ]; then
    "$FWPREP" job -root "$ROOT" >/dev/null 2>&1 ||
      warn "fwprep job failed; launchd may not see the new daemons"
  fi
}

prepare_root() {
  section "preparing the iOS root"
  local -a keep_flag=()
  [ "$KEEP_FIRMWARE" = 1 ] && keep_flag=(-keep)

  if [ -n "$LOCAL_IPSW" ]; then
    [ -r "$LOCAL_IPSW" ] || die 5 "local IPSW is not readable: $LOCAL_IPSW"
    note "installing from $LOCAL_IPSW"
    check_space "$(nearest_existing "$ROOT")" 35 "unpacked root (from a local IPSW)"
    note "fwprep install -local-ipsw -firmware $FIRMWARE -root $ROOT -ikernel $IKERNEL -device $DEVICE ${keep_flag[*]:-}"
    local status=0
    set +e
    "$FWPREP" install -local-ipsw -firmware "$FIRMWARE" -root "$ROOT" \
      -ikernel "$IKERNEL" -device "$DEVICE" ${keep_flag[@]+"${keep_flag[@]}"} <"$LOCAL_IPSW"
    status=$?
    set -e
    [ "$status" -eq 0 ] || die 5 "fwprep install -local-ipsw failed (exit $status). The partial
  root is left in place; re-running continues from what is already there."
    return 0
  fi

  if ! firmware_present; then
    die 5 "no firmware in $FIRMWARE and no --local-ipsw/IDROID_LOCAL_IPSW given.
  Download the ~11 GB of IPSW members first:
    python3 /opt/idroid/docker/fetch-firmware.py --device $DEVICE --out $FIRMWARE
  or drop an existing firmware tree (or a local .ipsw, with --local-ipsw) into $FIRMWARE."
  fi
  note "firmware: $FIRMWARE"
  check_space "$(nearest_existing "$ROOT")" 40 "firmware plus unpacked root"
  note "fwprep install -firmware $FIRMWARE -root $ROOT -ikernel $IKERNEL -device $DEVICE ${keep_flag[*]:-}"
  local status=0
  set +e
  "$FWPREP" install -firmware "$FIRMWARE" -root "$ROOT" \
    -ikernel "$IKERNEL" -device "$DEVICE" ${keep_flag[@]+"${keep_flag[@]}"}
  status=$?
  set -e
  [ "$status" -eq 0 ] || die 5 "fwprep install failed (exit $status); see the log above.
  'fwprep install' finishes by running the firmware's /sbin/newfs_apfs under ikernel, so a
  success here also means ikernel starts on this kernel."
}

ensure_root() {
  section "iOS root"
  describe_root
  if root_initialized; then
    note "root looks initialized (.system-volume and private/var/.data-volume are present)"
    if [ "$MODE" = "run" ] && [ "$FORCE_PREP" = 1 ]; then
      note "IDROID_FORCE_PREP=1/--force-prep: re-running fwprep install anyway"
    else
      ROOT_READY=1
      [ "$MODE" = "run" ] && install_optional_guest_components
      return 0
    fi
  else
    note "root is not initialized"
  fi

  if [ "$MODE" = "check" ]; then
    note "a real start would run: fwprep install -firmware $FIRMWARE -root $ROOT -ikernel $IKERNEL"
    if ! firmware_present && [ -z "$LOCAL_IPSW" ]; then
      note "firmware directory $FIRMWARE is also empty, so preparation cannot start yet"
    fi
    return 0
  fi

  if [ "$ALLOW_PREP" = 0 ]; then
    die 5 "the root at $ROOT is not initialized and --no-prep was given. Prepare it first
  (idroid-run without --no-prep), or copy a prepared root and point IDROID_ROOT at it."
  fi
  [ -n "$FWPREP" ] || die 4 "fwprep is required to prepare the root but was not found"
  prepare_root
  if ! root_initialized; then
    die 5 "fwprep install exited 0 but $ROOT still lacks .system-volume and/or
  private/var/.data-volume. A run that stops inside the last step (newfs_apfs under
  ikernel) leaves the root incomplete; that is a kernel/CPU problem, not a missing file.
  Check the probe.sh output and the ikernel log above."
  fi
  note "root initialized"
  ROOT_READY=1
  install_optional_guest_components
}

# ------------------------------------------------------------------------ plan

build_argv() {
  ARGV=("$IKERNEL" "--root" "$ROOT" "--panel-port" "$PANEL_PORT" "--refresh" "$REFRESH")
  if [ ${#IKERNEL_EXTRA[@]} -gt 0 ]; then
    ARGV+=(${IKERNEL_EXTRA[@]+"${IKERNEL_EXTRA[@]}"})
  fi
  ARGV+=("$GUEST_TARGET")
}

print_plan() {
  build_argv
  section "plan"
  note "root:       $ROOT"
  note "firmware:   $FIRMWARE (used only when the root must be prepared)"
  note "panel port: $PANEL_PORT (the audio link is panel port + 1: $((PANEL_PORT + 1)))"
  note "refresh:    $REFRESH Hz"
  note "device:     $DEVICE"
  [ -z "$LOCAL_IPSW" ] || note "local IPSW: $LOCAL_IPSW"
  note "command:    $(printf '%q ' "${ARGV[@]}")"
  note "stop with:  Ctrl+C here, or 'wsl --terminate <distro>' from Windows"
}

# ------------------------------------------------------------------------- main

if [ "$(id -u)" != "0" ]; then
  warn "not running as root (uid $(id -u)). ikernel can work unprivileged if the kernel
  filesystems are already mounted and seccomp filters are permitted, but WSL's default user
  is root and so is the shape the Docker image runs in."
fi

check_arch
ensure_kernel_filesystems
check_seccomp
locate_binaries
ensure_root

if [ "$MODE" = "check" ]; then
  print_plan
  section "result"
  if [ "$ROOT_READY" = 1 ]; then
    note "checks passed and the root looks initialized; --check started nothing"
  else
    note "checks passed, but the root is not initialized yet: the first real start will"
    note "download/prepare firmware (about 11 GB and several minutes of CPU)."
  fi
  note "this result says the prerequisites exist, not that iOS boots"
  exit 0
fi

print_plan
section "starting ikernel"
note "launchd is the guest PID 1; the first boot of a fresh Data volume migrates ~49 system"
note "apps and takes minutes. No output does not mean a hang: watch which daemon restarts."
say "idroid-run: exec ${ARGV[*]}"
exec "${ARGV[@]}"
