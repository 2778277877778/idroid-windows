# `fwprep doctor`: pre-flight capability report

`fwprep doctor` answers the question a Windows launcher or support engineer has before
preparing firmware: **what can this host actually do, and which `fwprep` subcommands can
run natively here?**

It is deliberately conservative. Each host capability it reports (LZFSE, symlinks,
sparse files, hard links, free space, executable formats) is exercised, not inferred
from a successful import or a file existing. A check that cannot be completed reports
`unknown` with the exact error instead of guessing.

## Read-only guarantee

- `-firmware` and `-root` are only read (`stat`, directory listings, and file headers).
  Nothing under either path is created, renamed, truncated, or written.
- Capability checks create temporary directories and files in a writable probe location
  (the data volume first, then the current directory, then the system temp directory),
  and remove them before the command exits. The probe location is never inside
  `-firmware` or `-root`.
- The 1 GiB sparse probe is sparse and removed immediately.

## Usage

```text
fwprep doctor [-json] [-ikernel PATH] [-firmware DIR] [-root DIR] [-data DIR]
```

| Flag | Meaning |
| --- | --- |
| `-json` | Write one JSON object to stdout (for the launcher); no human prose. |
| `-ikernel PATH` | Inspect `ikernel`: exists, size, first four bytes / format, architecture, Unix executable bit, and whether this host OS can execute that format. |
| `-firmware DIR` | Check the three members `install` reads for the iPhone14,7 firmware set, their expected sizes, and interrupt markers (`.part`, `.part.chunks`). |
| `-root DIR` | Check the prepared-root markers and the APFS disk image beside the root. |
| `-data DIR` | Directory on the data volume whose free space is reported. Default: `-root`'s parent, else the `-firmware` directory, else the current directory. |

Every flag is optional. With no flags, `doctor` still reports host, LZFSE, symlink,
sparse, hardlink, free space, and the native-subcommand summary. The optional sections
are omitted when their flag was not given. The command exits 0 when it produced a report,
even when the news is bad; a flag/usage error exits non-zero.

## Status vocabulary

Every check and every summarized subcommand uses exactly one of three values:

- **`supported`**: for a check, it was exercised and the host did what `fwprep` needs;
  for a subcommand, every relevant check passed and no other known blocker applies.
- **`unsupported`**: for a check, it was exercised and the host refused or failed, with
  the exact error; for a subcommand, at least one requirement failed.
- **`unknown`**: the check could not be completed or measured, so no claim is made; for a
  subcommand, at least one requirement is unknown and none failed. This is never a soft
  "no" and never a guess.

The summary combines the checks with the worst answer winning: any `unsupported` makes
the subcommand `unsupported`; otherwise any `unknown` makes it `unknown`; only when all
relevant checks are `supported` is the subcommand `supported`. Every verdict carries a
list of reasons.

## Checks

### Host

`os`, `arch`, `go_version`, `cgo_enabled`, and the executable path. `cgo_enabled` comes
from the binary's recorded build settings (`CGO_ENABLED`), not from an environment
variable. It is `enabled`, `disabled`, or `unknown`.

### LZFSE (cgo)

The cgo library is `github.com/blacktop/lzfse-cgo` v1.3.0. The module source in the Go
module cache exposes `EncodeBuffer` and `DecodeBuffer`, so the doctor performs a **real
round-trip**: it LZFSE-encodes a deterministic 2 KiB payload, decodes the result, and
compares the bytes. A build that merely links the library does not count as support.

Reported: input bytes, compressed bytes, output bytes, `round_trip`, status, and any
error. If the encoder or decoder returns nothing or the bytes differ, the status is
`unsupported`.

### Symbolic links

Creates a temporary directory, a target file, and a symbolic link, then reads the target
through the link and verifies the content. On Windows, `os.Symlink` commonly fails with
`ERROR_PRIVILEGE_NOT_HELD` (1314); the report shows the exact error, the numeric errno,
and a hint about Developer Mode or `SeCreateSymbolicLinkPrivilege`.

### Sparse files

Creates a temporary file, marks it sparse if the platform has a per-file flag
(`FSCTL_SET_SPARSE` through `golang.org/x/sys/windows.DeviceIoControl` on Windows; Unix
relies on `truncate(2)` leaving holes), extends it to 1 GiB, and compares the logical
size with the bytes actually allocated:

- Windows: `FILE_STANDARD_INFO.AllocationSize` via `GetFileInformationByHandleEx`.
- Unix: `st_blocks * 512` from `syscall.Stat_t`.

If allocation cannot be measured, `allocated_size` is `null`, `allocated_known` is
`false`, and the status is `unknown`. `fsutil` is not used.

### Hard links

Creates a file, `os.Link`s it to a second name, verifies `os.SameFile`, and reads through
the second name. `extract` can fall back to copying when hard links are refused, so an
unsupported hard-link check is noted but does not make `extract` unsupported.

### Free space (data volume)

Build-tagged helpers: `syscall.Statfs` (`Bavail * Bsize` free, `Blocks * Bsize` total)
on Unix, `GetDiskFreeSpaceExW` on Windows. If the requested path does not exist yet, the
nearest existing ancestor is measured and `measured_at` records it. The report includes
exact bytes; the human output also shows GiB.

### `-ikernel PATH`

Reports:

- whether the path exists and is a regular file, and its size;
- the first four bytes as hex and the format: `ELF`, `PE`, `Mach-O`, or `unknown`;
- the architecture read from the header (`arm64`, `amd64`, `386`, `arm`, `riscv64`,
  `loong64`); a universal Mach-O is reported as `universal`;
- the Unix executable bit (`executable_bit` is `null` on Windows, where Unix permission
  bits do not apply);
- `host_can_execute`: a format/architecture comparison against `runtime.GOOS` /
  `runtime.GOARCH`, not a guess from the file extension.

A Linux arm64 ELF on Windows is present and valid but **not executable natively**:
Windows cannot execute ELF binaries. The reason says so and suggests WSL2 (on ARM64
Windows) or a QEMU ARM64 Linux VM. WSL2/QEMU execution is not counted as "native".

### `-firmware DIR`

Checks the iPhone14,7 set from `install.go`:

| Member | Expected size |
| --- | ---: |
| `141-10327-223.dmg.aea` (System volume) | 8,388,608,000 |
| `141-09773-235.dmg.aea` (OS cryptex) | 2,415,919,104 |
| `DeviceTree.d27ap.im4p` | 51,568 |

Each member reports `present`, actual size, expected size, and `size_matches`. Sizes are
compared exactly because `install` uses these constants. Any `*.part` or
`*.part.chunks` file produces a warning naming the interrupted downloads. The directory
itself is only read.

### `-root DIR`

Checks the markers `install` leaves (`.system-volume`, `private/var/.data-volume`) and
the disk image at the same location `data.go`'s `makeDisk` uses: the **sibling**
`../disks/disk0s1`, not `DIR/disks/disk0s1`. It reports the image's size, the four bytes
at offset 32 as hex, and whether they are the APFS `NXSB` magic. The magic is only read,
never written.

### Native-subcommand summary

For each of `install`, `cache`, `registry`, `data`, `job`, `ls`, `extract`, the doctor
adds the checks that subcommand actually needs:

- `install`: LZFSE, symlinks (the System volume contains them), sparse files (the 128 GiB
  `disks/disk0s1`), an executable `ikernel` (it always runs `newfs_apfs`), complete
  firmware, and enough free space.
- `cache`: pure file I/O plus memory-mapped cache files; no symlink, `ikernel`, or LZFSE
  requirement.
- `registry`: LZFSE decoding of the DeviceTree payload, then pure file I/O.
- `data`: symlinks (`private/var/db/timezone/localtime`), plus an executable `ikernel`
  and sparse-file support only when `disks/disk0s1` is missing or not `NXSB`; a valid
  existing disk means `ikernel` is not needed.
- `job`: launchd plists under the root; pure file I/O.
- `ls`: APFS reading; AEA firmware images additionally need LZFSE.
- `extract`: APFS symbolic links; AEA images additionally need LZFSE. Hard links fall
  back to copies.

`doctor` does not run these subcommands; their verdicts are derived from the capability
checks and from what each subcommand's code path requires. A `supported` verdict means
no known blocker, not that a particular input will succeed; `unsupported` and `unknown`
always carry the reason.

## Evidence from this host (2026-12-12)

Host: x64 Windows (`windows/amd64`), Go 1.27.3, cgo enabled, gcc. Built and tested from
`src/tools/fwprep` with:

```powershell
$env:GOPROXY='https://goproxy.cn,direct'; $env:CGO_ENABLED='1'; $env:CC='gcc'
go build -o C:\deepseekharnessWORKPLACE\idroid-win\build\fwprep.exe .
go test ./...
```

Result: `build_exit=0`; `ok idroid/tools/fwprep`, `ok idroid/tools/fwprep/aea`.

### `fwprep doctor -json`

Run from `C:\deepseekharnessWORKPLACE\idroid-win`:

```json
{
  "host": {
    "os": "windows",
    "arch": "amd64",
    "go_version": "go1.27.3",
    "cgo_enabled": "enabled",
    "executable": "C:\\deepseekharnessWORKPLACE\\idroid-win\\build\\fwprep.exe"
  },
  "lzfse": {
    "status": "supported",
    "round_trip": true,
    "input_bytes": 2070,
    "compressed_bytes": 284,
    "output_bytes": 2070
  },
  "symlink": {
    "status": "unsupported",
    "error": "symlink target C:\\deepseekharnessWORKPLACE\\idroid-win\\fwprep-doctor-symlink-3667114216\\link: A required privilege is not held by the client.",
    "errno": 1314,
    "hint": "Windows needs Developer Mode or the SeCreateSymbolicLinkPrivilege (an elevated administrator) to create symbolic links"
  },
  "sparse": {
    "status": "supported",
    "logical_size": 1073741824,
    "allocated_size": 0,
    "allocated_known": true,
    "probe_dir": "C:\\deepseekharnessWORKPLACE\\idroid-win\\fwprep-doctor-sparse-264072895",
    "detail": "the file system allocated 0 bytes for a 1.00 GiB (1073741824 bytes) file"
  },
  "hardlink": {
    "status": "supported",
    "detail": "created a hard link and read the file through it"
  },
  "free_space": {
    "status": "supported",
    "path": "C:\\deepseekharnessWORKPLACE\\idroid-win",
    "free_bytes": 104165666816,
    "total_bytes": 497375580160
  },
  "commands": [
    {
      "name": "install",
      "status": "unsupported",
      "reasons": [
        "LZFSE round-trip works, so the AEA firmware images can be decrypted",
        "symbolic links cannot be created (symlink target C:\\deepseekharnessWORKPLACE\\idroid-win\\fwprep-doctor-symlink-3667114216\\link: A required privilege is not held by the client.); the System volume contains them",
        "sparse files work, so disks/disk0s1 can be 128 GiB without occupying 128 GiB",
        "ikernel not checked: pass -ikernel PATH (install runs its newfs_apfs)",
        "firmware not checked: pass -firmware DIR"
      ]
    },
    {
      "name": "cache",
      "status": "supported",
      "reasons": [
        "reads, patches and memory-maps cache files; needs no symlinks, ikernel or LZFSE"
      ]
    },
    {
      "name": "registry",
      "status": "supported",
      "reasons": [
        "the DeviceTree's LZFSE payload can be decoded; registry.bin is written with pure file I/O"
      ]
    },
    {
      "name": "data",
      "status": "unsupported",
      "reasons": [
        "symbolic links cannot be created (symlink target C:\\deepseekharnessWORKPLACE\\idroid-win\\fwprep-doctor-symlink-3667114216\\link: A required privilege is not held by the client.); prepareData creates private/var/db/timezone/localtime",
        "root not checked: pass -root DIR to see whether disks/disk0s1 already exists",
        "ikernel not checked: pass -ikernel PATH (it formats a missing disks/disk0s1)",
        "sparse files work for a new 128 GiB disks/disk0s1"
      ]
    },
    {
      "name": "job",
      "status": "supported",
      "reasons": [
        "writes launchd plists under the root; pure file I/O with no symlinks or ikernel"
      ]
    },
    {
      "name": "ls",
      "status": "supported",
      "reasons": [
        "reads APFS, and decrypts AEA firmware images with a working LZFSE round-trip"
      ]
    },
    {
      "name": "extract",
      "status": "unsupported",
      "reasons": [
        "APFS symbolic links cannot be created (symlink target C:\\deepseekharnessWORKPLACE\\idroid-win\\fwprep-doctor-symlink-3667114216\\link: A required privilege is not held by the client.)",
        "AEA firmware images can be decrypted"
      ]
    }
  ]
}
```

### `fwprep doctor -firmware <temp>`

The temp directory contained a fake `141-10327-223.dmg.aea.part` and its
`.part.chunks` list, so the interrupted-download warning is visible; the complete
members were absent:

```text
fwprep doctor: read-only capability report for preparing firmware
nothing in the firmware directory or the root is modified; probe files are temporary

host
  os             windows
  arch           amd64
  go             go1.27.3
  cgo            enabled
  executable     C:\deepseekharnessWORKPLACE\idroid-win\build\fwprep.exe

lzfse (cgo, github.com/blacktop/lzfse-cgo)
  status         supported
  round-trip     2070 bytes -> 284 compressed -> 2070 bytes, identical

symlink
  status         unsupported
  error          symlink target C:\deepseekharnessWORKPLACE\idroid-win\fwprep-doctor-symlink-4263817465\link: A required privilege is not held by the client.
  errno          1314
  hint           Windows needs Developer Mode or the SeCreateSymbolicLinkPrivilege (an elevated administrator) to create symbolic links

sparse files
  status         supported
  probe          C:\deepseekharnessWORKPLACE\idroid-win\fwprep-doctor-sparse-3244711402
  logical        1.00 GiB (1073741824 bytes)
  allocated      0 bytes
  detail         the file system allocated 0 bytes for a 1.00 GiB (1073741824 bytes) file

hardlink
  status         supported
  detail         created a hard link and read the file through it

free space (data volume)
  status         supported
  path           C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-firmware
  free           97.49 GiB (104675627008 bytes)
  total          463.22 GiB (497375580160 bytes)

ikernel
  not checked (pass -ikernel PATH)

firmware
  dir            C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-firmware
  device         iPhone14,7
  status         unsupported
  member         141-10327-223.dmg.aea        missing (expected 7.81 GiB (8388608000 bytes))
  member         141-09773-235.dmg.aea        missing (expected 2.25 GiB (2415919104 bytes))
  member         DeviceTree.d27ap.im4p        missing (expected 50.36 KiB (51568 bytes))
  warning        partial download files are present: 141-10327-223.dmg.aea.part, 141-10327-223.dmg.aea.part.chunks

root
  not checked (pass -root DIR)

subcommands that can run natively here
  install    unsupported
    - LZFSE round-trip works, so the AEA firmware images can be decrypted
    - symbolic links cannot be created (symlink target C:\deepseekharnessWORKPLACE\idroid-win\fwprep-doctor-symlink-4263817465\link: A required privilege is not held by the client.); the System volume contains them
    - sparse files work, so disks/disk0s1 can be 128 GiB without occupying 128 GiB
    - ikernel not checked: pass -ikernel PATH (install runs its newfs_apfs)
    - firmware is incomplete at C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-firmware
    - free space on the data volume is sufficient (97.49 GiB (104675627008 bytes) free)
  cache      supported
    - reads, patches and memory-maps cache files; needs no symlinks, ikernel or LZFSE
  registry   supported
    - the DeviceTree's LZFSE payload can be decoded; registry.bin is written with pure file I/O
  data       unsupported
    - symbolic links cannot be created (symlink target C:\deepseekharnessWORKPLACE\idroid-win\fwprep-doctor-symlink-4263817465\link: A required privilege is not held by the client.); prepareData creates private/var/db/timezone/localtime
    - root not checked: pass -root DIR to see whether disks/disk0s1 already exists
    - ikernel not checked: pass -ikernel PATH (it formats a missing disks/disk0s1)
    - sparse files work for a new 128 GiB disks/disk0s1
  job        supported
    - writes launchd plists under the root; pure file I/O with no symlinks or ikernel
  ls         supported
    - reads APFS, and decrypts AEA firmware images with a working LZFSE round-trip
  extract    unsupported
    - APFS symbolic links cannot be created (symlink target C:\deepseekharnessWORKPLACE\idroid-win\fwprep-doctor-symlink-4263817465\link: A required privilege is not held by the client.)
    - AEA firmware images can be decrypted

4 of 7 subcommands can run natively on windows/amd64.
```

### Synthetic `-ikernel` and `-root` check

To show the format/architecture decision and the root check without firmware, a
synthetic arm64 Linux ELF and a synthetic prepared root were supplied. This is a
synthetic 4 KiB ELF header, not a real `ikernel`; the point is the format decision.

```text
ikernel
  path           C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-inputs\ikernel
  status         unsupported
  size           4.00 KiB (4096 bytes)
  format         ELF
  arch           arm64
  magic          7f 45 4c 46
  exec bit       not applicable (this host has no Unix permission bits)
  host can run   no
  reason         Windows cannot execute Linux ELF binaries natively; run fwprep inside WSL2 (ARM64) or a QEMU ARM64 Linux VM

root
  dir            C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-inputs\root
  status         supported
  marker         .system-volume               present
  marker         private/var/.data-volume     present
  disk           C:\Users\szwht\AppData\Local\Temp\fwprep-doctor-inputs\disks\disk0s1
  disk present   present
  disk size      128.00 KiB (131072 bytes)
  disk magic     4e 58 53 42 (NXSB)
```

### What this host's report means

- **Symlinks: unsupported** (errno 1314, `ERROR_PRIVILEGE_NOT_HELD`). This is the
  ordinary Windows state without Developer Mode or `SeCreateSymbolicLinkPrivilege`.
- **Sparse files: supported** (1 GiB logical, 0 bytes allocated).
- **Hard links: supported.**
- **LZFSE: supported** by a real 2070-byte round-trip.
- **`install`: unsupported.** The System volume contains symbolic links, so extraction
  fails on this Windows host; `install` also runs an arm64 Linux `ikernel` for
  `newfs_apfs`, which Windows cannot execute natively.
- **`data`: unsupported.** `prepareData` always creates
  `private/var/db/timezone/localtime` as a symbolic link. Even with an existing NXSB
  `disks/disk0s1` (so `ikernel` is not needed), the symlink still blocks it.
- **`extract`: unsupported** for the same APFS-symlink reason.
- **`cache`, `registry`, `job`, `ls`: supported natively** (4 of 7). They only need file
  I/O, memory mapping, and the working LZFSE library; none needs symlinks or `ikernel`.
- On ARM64 Windows the format decision for `ikernel` would still be "Linux ELF cannot run
  natively"; the correct route remains WSL2 (ARM64) or a QEMU ARM64 Linux VM. On x64
  Windows the QEMU route is the only one.

## Implementation notes

| File | Role |
| --- | --- |
| `src/tools/fwprep/doctor.go` | Report, probes, format detection, summaries, human and JSON output. |
| `src/tools/fwprep/doctor_test.go` | Table-driven tests with temp dirs and synthetic headers; no firmware needed. |
| `src/tools/fwprep/doctor_unix.go` | Unix free-space (`syscall.Statfs`) and allocation (`st_blocks`) helpers. |
| `src/tools/fwprep/doctor_windows.go` | Windows free-space (`GetDiskFreeSpaceExW`), sparse (`FSCTL_SET_SPARSE`), allocation (`FILE_STANDARD_INFO`) helpers. |
| `src/tools/fwprep/main.go` | `doctor` dispatch and usage line only. |

The build-tagged helpers exist because `syscall.Statfs` and
`golang.org/x/sys/windows` cannot appear in the same cross-platform file. They are new
files, not edits to existing `fwprep` sources.

The tests cover:

- format detection for synthetic ELF/PE/Mach-O headers and unknown/short input;
- the host-execution matrix for every format/OS/architecture combination, including
  "Linux ELF on Windows = no";
- real LZFSE round-trip;
- all three filesystem probes, accepting `supported` or `unsupported` as the host
  dictates, but requiring cleanup;
- free-space measurement, including the missing-path ancestor case;
- `ikernel`, firmware, and root inspection with synthetic files;
- summary composition (all-supported, unchecked inputs, Windows defaults, broken LZFSE,
  formatted disk without `ikernel`, insufficient free space);
- both output modes, and a before/after snapshot proving `-firmware` and `-root` are
  byte-for-byte unchanged.

## Limitations, stated honestly

- The LZFSE round-trip proves the linked codec encodes and decodes one payload. It does
  not prove every AEA archive in the wild decodes; `ls`/`install` still report their own
  errors.
- The `cache` and `job` verdicts are static assessments (their code paths need only file
  I/O and, for `cache`, memory mapping); the doctor does not execute those subcommands.
- Symlink support can be enabled after the fact (Developer Mode / privilege). Re-run the
  doctor after changing it; the report is a snapshot of the current process token.
- Sparse and free-space numbers are measured on the chosen probe / data volume. If the
  data volume cannot host a probe, the sparse check falls back and says so in `note`;
  allocation is `null` when the platform cannot measure it.
- `host_can_execute` answers "can this OS/CPU execute this file format directly". It
  does not mean WSL2 or QEMU are unavailable; those are the recommended runtime layers,
  but they are not native execution and the summary correctly does not count them.
- The firmware check is for the iPhone14,7 set in `install.go`. A watch firmware has no
  cryptex and would need its own expected set.
- The root disk image is the sibling `disks/disk0s1` that `makeDisk` uses, not a
  `disk0s1` inside the root directory.
- The doctor does not check write permissions on the root or firmware directories; it
  only reads them. The preparing commands will report their own permission errors.
- The doctor is read-only with respect to inputs, but it does create and remove temporary
  probe directories. If the host denies temporary directory creation everywhere, the
  affected checks report `unknown` with that exact error.
