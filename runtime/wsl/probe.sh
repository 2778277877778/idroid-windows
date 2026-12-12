#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# idroid-probe: check the hard prerequisites of the iDroid runtime on this kernel.
#
# Run it *inside* the imported WSL2 distribution (or any arm64 Linux that runs the
# iDroid rootfs) before blaming iDroid for a boot that does not come up:
#
#   wsl -d iDroid -u root -e /bin/sh -c /opt/idroid/idroid-probe
#   bash runtime/wsl/probe.sh          # same thing, from a checkout
#
# It prints, and exits non-zero when a prerequisite that PORTING_AUDIT.md calls
# "missing one fails the boot, it does not just get slower" is absent:
#
#   * machine type and kernel release, host page size
#   * LSE atomics and pointer authentication (HWCAP flags in /proc/cpuinfo)
#   * prctl(PR_PAC_SET_ENABLED_KEYS) - what ikernel calls before it maps the shared cache
#     (kernel/signals.cpp:317); on a CPU with PAuth, failure here is fatal at startup
#   * seccomp: the kernel exposes it, a filter can actually be installed, and SIGSYS
#     delivery works (ikernel's SECCOMP_RET_TRAP filter)
#   * memfd_create, a MAP_SHARED mapping visible across fork, MAP_FIXED at a chosen address
#   * /proc, /dev/null, /dev/shm
#   * RAM, free disk, and whether the panel/audio ports 27042/27043 are free
#
# Options:
#   --soft     report the resource minimums (RAM, disk) and the kernel-version/page-size
#              mismatches as warnings instead of failures. This does not make a boot more
#              likely; it only changes this script's exit code.
#   --json     also print the collected facts as one JSON object on stdout
#   --help
#
# Exit codes: 0 all hard prerequisites present, 1 a hard prerequisite failed, 2 usage.
#
# Honest limits: a PASS here means "these prerequisites are present". It does not mean
# iDroid boots, and nothing in this script starts, stops or modifies a running system.

set -uo pipefail

SOFT=0
WANT_JSON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --soft) SOFT=1; shift ;;
    --json) WANT_JSON=1; shift ;;
    -h|--help) sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'idroid-probe: unknown option %s (see --help)\n' "$1" >&2; exit 2 ;;
  esac
done

PASS=0
WARN=0
FAIL=0
JSON=()

pass()  { PASS=$((PASS + 1)); printf '  [ ok ] %s\n' "$*"; }
warn()  { WARN=$((WARN + 1)); printf '  [warn] %s\n' "$*"; }
hard()  { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$*"; }
section() { printf '\n== %s\n' "$*"; }
note()  { printf '         %s\n' "$*"; }
fact()  { JSON+=("$1"); }

# A failed check that --soft can downgrade.
judge() {
  # judge "<message>" -> hard failure, or warning under --soft
  if [ "$SOFT" = 1 ]; then
    warn "$* (downgraded by --soft)"
  else
    hard "$*"
  fi
}

have() { command -v "$1" >/dev/null 2>&1; }

# A directory for temporary probe programs; removed on exit.
TMPDIR_PROBE="${TMPDIR:-/tmp}/idroid-probe.$$"
cleanup() { rm -rf -- "$TMPDIR_PROBE" 2>/dev/null || true; }
trap cleanup EXIT

# ---------------------------------------------------------------------- platform

section "platform"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
UNAME_M="$(uname -m 2>/dev/null || echo unknown)"
UNAME_R="$(uname -r 2>/dev/null || echo unknown)"
printf '  uname -srm: '; uname -srm 2>/dev/null || printf '%s %s %s\n' "$UNAME_S" "$UNAME_M" "$UNAME_R"
fact "\"uname\": \"$UNAME_S $UNAME_M $UNAME_R\""

IS_LINUX=0
[ "$UNAME_S" = "Linux" ] && IS_LINUX=1

case "$UNAME_M" in
  aarch64|arm64) pass "machine is $UNAME_M (arm64: no instruction translation)" ; fact '"machine_ok": true' ;;
  x86_64|amd64|i?86)
    hard "machine is $UNAME_M, not arm64: the iDroid image and ikernel are arm64 binaries.
         WSL2 on x64 Windows is x86_64, and qemu-user is not a workaround (the guest svc
         would be decoded by QEMU, so seccomp sees QEMU's PC: PORTING_AUDIT.md 1.6).
         On Windows x64 the runtime is QEMU full-system emulation, not WSL."
    fact '"machine_ok": false' ;;
  *)
    hard "unexpected machine type '$UNAME_M'; iDroid needs aarch64" ; fact '"machine_ok": false' ;;
esac
[ "$IS_LINUX" = 1 ] || note "not running on Linux ($UNAME_S): the checks below are for the guest kernel and mostly cannot work here."

# kernel release
KMAJOR=$(printf '%s' "$UNAME_R" | sed -n 's/^\([0-9][0-9]*\)\..*/\1/p')
KMINOR=$(printf '%s' "$UNAME_R" | sed -n 's/^[0-9][0-9]*\.\([0-9][0-9]*\).*/\1/p')
KERNEL_OLD=0
if [ -n "${KMAJOR:-}" ] && [ -n "${KMINOR:-}" ]; then
  if [ "$IS_LINUX" = 1 ] && { [ "$KMAJOR" -lt 5 ] || { [ "$KMAJOR" -eq 5 ] && [ "$KMINOR" -lt 13 ]; }; }; then
    KERNEL_OLD=1
    note "kernel $UNAME_R predates 5.13, which added PR_PAC_SET_ENABLED_KEYS; a 5.10 with the Android GKI backport also works"
  elif [ "$IS_LINUX" = 1 ]; then
    pass "kernel $UNAME_R is 5.13 or later (PR_PAC_SET_ENABLED_KEYS exists)"
  fi
  fact "\"kernel\": \"$UNAME_R\""
else
  note "cannot parse a kernel version out of '$UNAME_R'"
fi

if have getconf; then
  PAGE_SIZE="$(getconf PAGESIZE 2>/dev/null || echo '')"
  if [ -n "$PAGE_SIZE" ]; then
    fact "\"page_size\": $PAGE_SIZE"
    if [ "$PAGE_SIZE" = "4096" ]; then
      pass "getconf PAGESIZE: $PAGE_SIZE (what ikernel's guest mapping expects)"
    else
      warn "getconf PAGESIZE: $PAGE_SIZE, not 4096. iOS assumes 16 KiB pages; a host page
         size other than 4 KiB is untested with ikernel (PORTING_AUDIT.md 8.3). This is a
         risk to measure, not a proven blocker."
    fi
  fi
else
  warn "getconf is missing; cannot read the page size"
fi

# ------------------------------------------------------------------- cpu features

section "CPU features (/proc/cpuinfo)"
FEATURES=""
if [ -r /proc/cpuinfo ]; then
  FEATURES="$(awk '/^[Ff]eatures/{sub(/^[Ff]eatures[[:space:]]*:[[:space:]]*/, ""); print; exit}' /proc/cpuinfo 2>/dev/null || true)"
fi
if [ -n "$FEATURES" ]; then
  note "Features: $FEATURES"
  fact "\"cpu_features\": \"$FEATURES\""
  has_feature() {
    printf ' %s ' "$FEATURES" | grep -q " $1 "
  }
  # LSE atomics. The kernel exposes HWCAP_ATOMICS as "atomics"; some trees also print "lse".
  if has_feature atomics || has_feature lse; then
    pass "LSE atomics present (atomics/lse)"
    fact '"lse": true'
  else
    hard "no LSE atomics (neither 'atomics' nor 'lse' in /proc/cpuinfo Features).
         KNOWN-ISSUES.md:64 says iDroid does not software-emulate LSE; without LSE the
         guest cannot run at all on this CPU."
    fact '"lse": false'
  fi
  # Pointer authentication. "paca"/"pacg" are HWCAP_PACA/HWCAP_PACG.
  if has_feature paca || has_feature pacg || has_feature pauth; then
    PAUTH=1
    pass "pointer authentication present (paca/pacg): the PAC keys must be switchable"
  else
    PAUTH=0
    note "no pointer authentication: ikernel rewrites AUT*/PAC* uses and falls back in"
    note "software (isa_compat.cpp), which is the path KNOWN-ISSUES.md documents"
  fi
  fact "\"pauth\": $([ "$PAUTH" = 1 ] && echo true || echo false)"
  for feat in asimd jscvt lrcpc rcpc flagm fp; do
    if has_feature "$feat"; then pass "feature '$feat' present"; else note "feature '$feat' not advertised"; fi
  done
else
  warn "/proc/cpuinfo has no Features line; cannot check LSE or pointer authentication"
  PAUTH=0
fi

# -------------------------------------------------------------------- PAC prctl

section "prctl(PR_PAC_SET_ENABLED_KEYS) - what ikernel does before mapping the cache"

CC=""
for candidate in cc gcc clang aarch64-linux-gnu-gcc; do
  if have "$candidate"; then CC=$candidate; break; fi
done

PAC_RESULT="unknown"
SECCOMP_INSTALL="unknown"
SIGSYS_DELIVERY="unknown"

write_c_probe() {
  mkdir -p "$TMPDIR_PROBE"
  cat >"$TMPDIR_PROBE/probe.c" <<'CEOF'
/* iDroid runtime probe: pointer-authentication keys and the seccomp trap path.
 * SPDX-License-Identifier: GPL-3.0-or-later */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/auxv.h>
#include <unistd.h>

#ifndef PR_PAC_SET_ENABLED_KEYS
#define PR_PAC_SET_ENABLED_KEYS 60
#endif
#ifndef PR_PAC_GET_ENABLED_KEYS
#define PR_PAC_GET_ENABLED_KEYS 61
#endif
#ifndef HWCAP_PACA
#define HWCAP_PACA (1UL << 30)
#endif
#ifndef HWCAP_PACG
#define HWCAP_PACG (1UL << 31)
#endif

static volatile sig_atomic_t g_sigsys = 0;

static void on_sigsys(int sig, siginfo_t *si, void *uc) {
  (void)uc;
  if (sig == SIGSYS) g_sigsys = (si && si->si_code == SYS_SECCOMP) ? 2 : 1;
}

int main(void) {
  unsigned long hwcap = getauxval(AT_HWCAP);
  int has_paca = (hwcap & HWCAP_PACA) != 0;
  int has_pacg = (hwcap & HWCAP_PACG) != 0;
  printf("hwcap_paca=%d hwcap_pacg=%d\n", has_paca, has_pacg);

  /* 1. The call ikernel makes: enable-mask 0xf, then read the mask back. */
  errno = 0;
  int rc = prctl(PR_PAC_SET_ENABLED_KEYS, 0xf, 0, 0, 0);
  int set_errno = errno;
  errno = 0;
  long mask = prctl(PR_PAC_GET_ENABLED_KEYS, 0, 0, 0, 0);
  int get_errno = errno;
  printf("pac_set_rc=%d pac_set_errno=%d (%s)\n", rc, set_errno, strerror(set_errno));
  printf("pac_get_mask=%ld pac_get_errno=%d (%s)\n", mask, get_errno, strerror(get_errno));
  if (rc == 0) {
    printf("pac_result=ok\n");
  } else if (set_errno == EINVAL) {
    printf("pac_result=unsupported\n");
  } else {
    printf("pac_result=failed\n");
  }

  /* 2. They cannot be re-enabled once disabled: do not try, the kernel refuses. */

  /* 3. seccomp: install a filter exactly the way ikernel does (SECCOMP_SET_MODE_FILTER,
   *    no TSYNC here so a single thread is enough), trapping getpid to prove SIGSYS. */
  struct sock_filter filter[] = {
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_getpid, 0, 1),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_TRAP),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = {sizeof(filter) / sizeof(filter[0]), filter};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
    printf("seccomp_install=failed nn_privs_errno=%d (%s)\n", errno, strerror(errno));
    return 0;
  }
  if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog) != 0) {
    printf("seccomp_install=failed seccomp_errno=%d (%s)\n", errno, strerror(errno));
    return 0;
  }
  printf("seccomp_install=ok\n");

  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = on_sigsys;
  sa.sa_flags = SA_SIGINFO;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSYS, &sa, NULL);
  fflush(stdout);
  /* With the trap filter installed this syscall raises SIGSYS instead of running. */
  (void)syscall(SYS_getpid);
  printf("sigsys_delivery=%s\n", g_sigsys == 2 ? "ok" : (g_sigsys ? "handler-no-code" : "missing"));
  return 0;
}
CEOF
}

if [ "$IS_LINUX" = 1 ] && [ -n "$CC" ]; then
  write_c_probe
  if "$CC" -O0 -Wall -o "$TMPDIR_PROBE/probe" "$TMPDIR_PROBE/probe.c" 2>"$TMPDIR_PROBE/cc.log"; then
    PROBE_OUT="$("$TMPDIR_PROBE/probe" 2>&1)"
    PROBE_RC=$?
    printf '%s\n' "$PROBE_OUT" | sed 's/^/         /'
    case "$PROBE_OUT" in
      *pac_result=ok*)          PAC_RESULT="ok"; pass "PR_PAC_SET_ENABLED_KEYS succeeded (keys can be switched off)" ;;
      *pac_result=unsupported*) PAC_RESULT="unsupported"; note "PR_PAC_SET_ENABLED_KEYS is not supported by this kernel" ;;
      *pac_result=failed*)      PAC_RESULT="failed"; note "PR_PAC_SET_ENABLED_KEYS failed for another reason" ;;
    esac
    case "$PROBE_OUT" in
      *seccomp_install=ok*)     SECCOMP_INSTALL="ok"; pass "a seccomp filter could be installed" ;;
      *seccomp_install=failed*) SECCOMP_INSTALL="failed"; hard "installing a seccomp filter failed: ikernel's install_seccomp() treats that as fatal" ;;
    esac
    case "$PROBE_OUT" in
      *sigsys_delivery=ok*)          SIGSYS_DELIVERY="ok"; pass "SIGSYS delivery works (SECCOMP_RET_TRAP reached the handler)" ;;
      *sigsys_delivery=handler-no-code*) SIGSYS_DELIVERY="code-mismatch"; warn "a SIGSYS handler ran but si_code was not SYS_SECCOMP" ;;
      *sigsys_delivery=missing*)     SIGSYS_DELIVERY="missing"; hard "the trap filter was installed but SIGSYS never reached the handler: guest svc traps would die instead of being dispatched" ;;
    esac
    if [ "$PROBE_RC" -ne 0 ]; then
      note "the probe program exited with status $PROBE_RC (a SIGSYS default action would show as 159)"
    fi
  else
    warn "the C probe did not compile ($CC): $(tail -n 1 "$TMPDIR_PROBE/cc.log" 2>/dev/null)"
  fi
elif [ "$IS_LINUX" != 1 ]; then
  note "not Linux: skipping the C probe"
else
  warn "no C compiler (cc/gcc/clang) in this rootfs, so the PAC prctl and the seccomp
         SIGSYS path cannot be tested from C. The Debian-based iDroid image is slim and
         does not ship one; 'apt-get install -y gcc' inside the distribution makes this
         test possible. The file-based seccomp checks below are only availability, not
         proof that a filter installs."
fi
fact "\"pac_prctl\": \"$PAC_RESULT\""
fact "\"seccomp_install\": \"$SECCOMP_INSTALL\""
fact "\"sigsys_delivery\": \"$SIGSYS_DELIVERY\""

# Judgment for PAC, now that the kernel version and the feature flags are known.
if [ "$PAUTH" = 1 ]; then
  case "$PAC_RESULT" in
    ok) pass "CPU has PAC and the keys can be disabled: the shared cache can be mapped as shipped" ;;
    unsupported)
      hard "this CPU has pointer authentication but the kernel has no
         PR_PAC_SET_ENABLED_KEYS. ikernel would exit at startup with 'the processor has
         pointer authentication, and its keys cannot be turned off'
         (kernel/signals.cpp:317-319). Linux 5.13+ or a 5.10 kernel with the GKI backport
         is required on a PAC CPU."
      fact '"pac_fatal": true' ;;
    failed)
      hard "this CPU has pointer authentication and PR_PAC_SET_ENABLED_KEYS failed; ikernel
         exits at startup in that case (kernel/signals.cpp:317-319)" ;;
    unknown)
      judge "cannot verify that the PAC keys can be disabled (no C compiler); on a PAC CPU
         ikernel refuses to start without that. This is the one check worth installing gcc
         for" ;;
  esac
elif [ "$KERNEL_OLD" = 1 ] && [ "$PAC_RESULT" = "unsupported" ]; then
  [ -n "$FEATURES" ] && note "no PAC on this CPU and no PAC prctl in the kernel: consistent,"
  [ -n "$FEATURES" ] && note "ikernel takes its software fallback path rather than the key-control path"
elif [ "$KERNEL_OLD" = 1 ] && [ -n "$FEATURES" ]; then
  pass "no pointer authentication on this CPU, so the missing PAC prctl does not matter"
fi

# --------------------------------------------------------------------- seccomp

section "seccomp availability (file-based)"
ACTION_FILE=/proc/sys/kernel/seccomp/actions_avail
if [ -r "$ACTION_FILE" ]; then
  ACTIONS="$(cat "$ACTION_FILE" 2>/dev/null || true)"
  pass "kernel seccomp actions: $ACTIONS"
  fact "\"seccomp_actions\": \"$ACTIONS\""
  case "$ACTIONS" in
    *trap*) pass "SECCOMP_RET_TRAP is available (what ikernel's filter returns)" ;;
    *) hard "the kernel's seccomp actions do not include 'trap'; guest svc trapping would not work" ;;
  esac
else
  hard "no $ACTION_FILE: this kernel does not expose seccomp filters, and ikernel's
         install_seccomp() treats that as fatal"
fi
if [ -r /proc/self/status ]; then
  CURRENT="$(sed -n 's/^Seccomp:[[:space:]]*//p' /proc/self/status 2>/dev/null || true)"
  fact "\"seccomp_mode\": \"${CURRENT:-unknown}\""
  case "${CURRENT:-}" in
    ""|0|"0 (mode: none)"|"0 (mode: disabled)") pass "this probe process is not under a seccomp filter (mode ${CURRENT:-unknown})" ;;
    *) warn "this probe process is already under a seccomp filter (Seccomp: $CURRENT): an
         outer profile can block the filter ikernel installs. WSL2 installs none; Docker's
         default profile does (hence --security-opt seccomp=unconfined in Dockerfile:12)." ;;
  esac
fi

# ------------------------------------------------------- memfd / shared / MAP_FIXED

section "memfd, shared memory across fork, MAP_FIXED"

PY=""
for candidate in python3 python; do
  if have "$candidate"; then PY=$candidate; break; fi
done

if [ "$IS_LINUX" = 1 ] && [ -n "$PY" ]; then
  mkdir -p "$TMPDIR_PROBE"
  cat >"$TMPDIR_PROBE/memtest.py" <<'PYEOF'
# SPDX-License-Identifier: GPL-3.0-or-later
import ctypes, ctypes.util, mmap, os, sys

def emit(k, v):
    print("%s=%s" % (k, v))

# 1. memfd_create (kernel/shm.cpp uses it for the shared kernel arena).
try:
    fd = os.memfd_create("idroid-probe", 0)
except Exception as e:
    emit("memfd", "failed:%s" % e)
    sys.exit(0)
os.ftruncate(fd, 1 << 20)
emit("memfd", "ok")

# 2. A MAP_SHARED mapping of that fd, inherited across fork at the same address.
m = mmap.mmap(fd, 1 << 20)
m[0:4] = b"idrt"
pid = os.fork()
if pid == 0:
    ok = m[0:4] == b"idrt"
    m[4:8] = b"FORK"
    os._exit(0 if ok else 7)
_, status = os.waitpid(pid, 0)
child_ok = os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
visible = m[4:8] == b"FORK"
emit("fork_shared", "ok" if (child_ok and visible) else "failed")

# 3. MAP_FIXED at a chosen non-zero address (ikernel places the guest at fixed addresses).
libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6", use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                      ctypes.c_int, ctypes.c_long]
PROT_READ, PROT_WRITE = 1, 2
MAP_SHARED, MAP_FIXED = 1, 0x10
addr = 0x3000000000
p = libc.mmap(ctypes.c_void_p(addr), 1 << 20, PROT_READ | PROT_WRITE,
              MAP_SHARED | MAP_FIXED, fd, 0)
if p == addr:
    emit("map_fixed", "ok")
else:
    emit("map_fixed", "failed:%s" % ctypes.get_errno())
PYEOF
  MEM_OUT="$("$PY" "$TMPDIR_PROBE/memtest.py" 2>&1)"
  printf '%s\n' "$MEM_OUT" | sed 's/^/         /'
  case "$MEM_OUT" in
    *memfd=ok*)          pass "memfd_create works" ; fact '"memfd": "ok"' ;;
    *memfd=failed*)      hard "memfd_create failed: ikernel's 8 GiB shared arena needs it (kernel/shm.cpp:161-171)" ; fact '"memfd": "failed"' ;;
    *)                   warn "the memfd test produced no verdict" ;;
  esac
  case "$MEM_OUT" in
    *fork_shared=ok*)    pass "a MAP_SHARED mapping is visible across fork (shared kernel state)" ; fact '"fork_shared": "ok"' ;;
    *fork_shared=failed*) hard "a MAP_SHARED mapping was not shared across fork: every iOS process would see its own kernel state" ; fact '"fork_shared": "failed"' ;;
  esac
  case "$MEM_OUT" in
    *map_fixed=ok*)      pass "MAP_FIXED placed a mapping at a chosen address" ; fact '"map_fixed": "ok"' ;;
    *map_fixed=failed*)  warn "MAP_FIXED at 0x3000000000 failed; ikernel maps the guest at fixed
         addresses, so check this first if it fails to start (mmap_min_addr/ASLR policy)" ; fact '"map_fixed": "failed"' ;;
  esac
elif [ "$IS_LINUX" = 1 ]; then
  if grep -qw memfd_create /proc/kallsyms 2>/dev/null; then
    pass "memfd_create appears in /proc/kallsyms (no python3 to actually call it)"
  else
    warn "neither python3 nor a memfd_create symbol was found; the shared arena is unverified"
  fi
else
  note "not Linux: skipping memfd/MAP_FIXED tests"
fi

# ------------------------------------------------------------------ filesystems

section "filesystems"
if [ "$IS_LINUX" = 1 ]; then
  if [ -r /proc/self/status ] && [ -r /proc/meminfo ]; then
    pass "/proc is mounted and readable"
  else
    hard "/proc is missing or unreadable; ikernel and the guest depend on it"
  fi
fi
if [ -e /dev/null ] && [ -w /dev/null ]; then pass "/dev/null exists and is writable"; else hard "/dev/null is missing or not writable"; fi
if [ -d /dev/shm ]; then pass "/dev/shm exists"; else warn "/dev/shm is missing (ikernel uses memfd, but some tools expect it)"; fi
if [ -d /sys/kernel ]; then pass "/sys is mounted"; else warn "/sys is not mounted"; fi

# ---------------------------------------------------------------- resources

section "resources"
if [ -r /proc/meminfo ]; then
  MEM_TOTAL_KB=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  MEM_AVAIL_KB=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  if [ -n "${MEM_TOTAL_KB:-}" ]; then
    MEM_TOTAL_GB=$(awk -v k="$MEM_TOTAL_KB" 'BEGIN {printf "%.1f", k/1048576}')
    MEM_AVAIL_GB=$(awk -v k="${MEM_AVAIL_KB:-0}" 'BEGIN {printf "%.1f", k/1048576}')
    note "MemTotal: ${MEM_TOTAL_KB} kB (${MEM_TOTAL_GB} GiB), MemAvailable: ${MEM_AVAIL_GB} GiB"
    fact "\"ram_gib\": $MEM_TOTAL_GB"
    if awk -v k="$MEM_TOTAL_KB" 'BEGIN {exit !(k >= 8 * 1024 * 1024)}'; then
      pass "RAM ${MEM_TOTAL_GB} GiB meets the 8 GiB minimum"
    else
      judge "RAM is ${MEM_TOTAL_GB} GiB, below the 8 GiB minimum in PORTING_AUDIT.md section 6.
         Increase the WSL memory limit (.wslconfig memory=) or the VM's RAM"
    fi
    if [ -n "${MEM_AVAIL_KB:-}" ] && awk -v k="$MEM_AVAIL_KB" 'BEGIN {exit !(k >= 4 * 1024 * 1024)}'; then
      pass "MemAvailable ${MEM_AVAIL_GB} GiB is enough to start"
    elif [ -n "${MEM_AVAIL_KB:-}" ]; then
      warn "only ${MEM_AVAIL_GB} GiB available right now; close something before booting"
    fi
  fi
else
  warn "cannot read /proc/meminfo"
fi

DATA_PATH="${IDROID_DATA:-/data}"
[ -d "$DATA_PATH" ] || DATA_PATH="/"
if have df; then
  DISK_FIELDS=$(df -Pk "$DATA_PATH" 2>/dev/null | awk 'NR==2 {print $2, $4}')
  DISK_TOTAL_KB=$(printf '%s' "$DISK_FIELDS" | awk '{print $1}')
  DISK_AVAIL_KB=$(printf '%s' "$DISK_FIELDS" | awk '{print $2}')
  case "${DISK_AVAIL_KB:-}" in
    ''|*[!0-9]*) DISK_AVAIL_KB="" ;;
  esac
  if [ -n "${DISK_AVAIL_KB:-}" ]; then
    DISK_AVAIL_GB=$(awk -v k="$DISK_AVAIL_KB" 'BEGIN {printf "%.1f", k/1048576}')
    DISK_TOTAL_GB=$(awk -v k="${DISK_TOTAL_KB:-0}" 'BEGIN {printf "%.1f", k/1048576}')
    note "free space on $DATA_PATH: ${DISK_AVAIL_GB} GiB${DISK_TOTAL_KB:+ of ${DISK_TOTAL_GB} GiB}"
    fact "\"disk_free_gib\": $DISK_AVAIL_GB"
    if awk -v k="$DISK_AVAIL_KB" 'BEGIN {exit !(k >= 50 * 1024 * 1024)}'; then
      pass "free disk ${DISK_AVAIL_GB} GiB meets the 50 GB minimum"
    else
      judge "free disk is ${DISK_AVAIL_GB} GiB, below the 50 GB minimum in PORTING_AUDIT.md
         section 6 (~11 GB firmware + ~28 GB unpacked root + the VHDX)"
    fi
  else
    warn "df produced no usable numbers for $DATA_PATH"
  fi
else
  warn "df is missing; cannot check free disk"
fi

# --------------------------------------------------------------------- ports

section "panel/audio ports"
check_port() {
  # check_port PORT LABEL -> pass/hard
  local port=$1 label=$2 busy=""
  if [ "$IS_LINUX" = 1 ] && [ -n "$PY" ]; then
    if "$PY" - "$port" <<'PYEOF' >/dev/null 2>&1
import socket, sys
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind(("127.0.0.1", port))
except OSError:
    sys.exit(1)
finally:
    s.close()
PYEOF
    then
      pass "port $port ($label) is free on 127.0.0.1"
      return 0
    else
      busy="bind to 127.0.0.1:$port failed"
    fi
  elif have ss; then
    if ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$port\$"; then
      busy="ss reports a listener"
    else
      pass "port $port ($label) is free (ss)"
      return 0
    fi
  elif [ -r /proc/net/tcp ]; then
    local hex
    hex=$(printf '%04x' "$port")
    if awk -v want="$hex" 'NR>1 { n = split($2, a, ":"); if (tolower(a[n]) == want) found = 1 } END { exit(found ? 0 : 1) }' /proc/net/tcp 2>/dev/null; then
      busy="/proc/net/tcp lists a listener"
    else
      pass "port $port ($label) is free (/proc/net/tcp)"
      return 0
    fi
  else
    warn "cannot test port $port ($label): no python3, ss or /proc/net/tcp"
    return 0
  fi
  hard "port $port ($label) is already in use ($busy). A previous ikernel may still be
         running; two boots share their kernel memory's files. Stop it first:
           wsl --terminate <distro>   (from Windows), or kill the old ikernel process"
}

check_port 27042 "panel link"
check_port 27043 "audio link"

# ------------------------------------------------------------------- summary

section "summary"
printf '  %d passed, %d warnings, %d failures\n' "$PASS" "$WARN" "$FAIL"
if [ "$WANT_JSON" = 1 ]; then
  printf '{'
  first=1
  for item in "${JSON[@]}"; do
    if [ "$first" = 1 ]; then first=0; else printf ', '; fi
    printf '%s' "$item"
  done
  printf ', "passed": %d, "warnings": %d, "failures": %d}\n' "$PASS" "$WARN" "$FAIL"
fi
if [ "$FAIL" -gt 0 ]; then
  printf '\nHARD PREREQUISITES FAILED (%d). iDroid cannot boot on this runtime as it is;\n' "$FAIL"
  printf 'fix the [FAIL] lines before looking at ikernel logs.\n'
  exit 1
fi
if [ "$WARN" -gt 0 ]; then
  printf '\nAll hard prerequisites are present; %d warning(s) to read.\n' "$WARN"
else
  printf '\nAll checks passed.\n'
fi
printf 'This is a prerequisite report, not a boot claim: nothing here starts iDroid.\n'
exit 0
