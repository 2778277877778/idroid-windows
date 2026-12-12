// SPDX-License-Identifier: GPL-3.0-or-later

// fwprep doctor is the pre-flight check for a host that is about to prepare firmware.
// It changes nothing in the firmware directory or the root: every capability it reports
// is exercised in a temporary directory that is removed again, and the firmware and root
// are only ever read. Each check reports supported, unsupported or unknown, and the
// summary says which fwprep subcommands can run natively on this host, with the reasons.
//
//	fwprep doctor [-json] [-ikernel PATH] [-firmware DIR] [-root DIR] [-data DIR]

package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"sort"
	"strings"
	"syscall"

	lzfse "github.com/blacktop/lzfse-cgo"
)

// The three answers every check gives. "unknown" is not a soft "no": it means the check
// could not be completed, so no claim is made either way.
const (
	statusSupported   = "supported"
	statusUnsupported = "unsupported"
	statusUnknown     = "unknown"
)

// doctorSparseSize is the logical size the sparse probe gives its temporary file: large
// enough that a file system which really allocates it is obvious, small enough to be a
// harmless page of disk when the probe removes it again.
const doctorSparseSize = int64(1 << 30) // 1 GiB

// winErrorPrivilegeNotHeld is ERROR_PRIVILEGE_NOT_HELD. It is compared numerically so
// this cross-platform file needs no Windows-only import; the Windows errno values are
// build-independent, and doctor_windows.go exercises the APIs that return them.
const winErrorPrivilegeNotHeld = 1314

// report is the doctor's whole answer. The optional sections are present only when the
// matching flag was given.
type report struct {
	Host      hostReport      `json:"host"`
	LZFSE     lzfseReport     `json:"lzfse"`
	Symlink   symlinkReport   `json:"symlink"`
	Sparse    sparseReport    `json:"sparse"`
	Hardlink  hardlinkReport  `json:"hardlink"`
	FreeSpace freeSpaceReport `json:"free_space"`
	IKernel   *ikernelReport  `json:"ikernel,omitempty"`
	Firmware  *firmwareReport `json:"firmware,omitempty"`
	Root      *rootReport     `json:"root,omitempty"`
	Commands  []commandReport `json:"commands"`
}

type hostReport struct {
	OS              string `json:"os"`
	Arch            string `json:"arch"`
	GoVersion       string `json:"go_version"`
	CGOEnabled      string `json:"cgo_enabled"` // enabled, disabled or unknown
	Executable      string `json:"executable"`
	ExecutableError string `json:"executable_error,omitempty"`
}

type lzfseReport struct {
	Status          string `json:"status"`
	RoundTrip       bool   `json:"round_trip"`
	InputBytes      int    `json:"input_bytes,omitempty"`
	CompressedBytes int    `json:"compressed_bytes,omitempty"`
	OutputBytes     int    `json:"output_bytes,omitempty"`
	Error           string `json:"error,omitempty"`
}

type symlinkReport struct {
	Status string `json:"status"`
	Error  string `json:"error,omitempty"`
	Errno  int    `json:"errno,omitempty"`
	Hint   string `json:"hint,omitempty"`
	Detail string `json:"detail,omitempty"`
}

type sparseReport struct {
	Status         string  `json:"status"`
	LogicalSize    int64   `json:"logical_size,omitempty"`
	AllocatedSize  *uint64 `json:"allocated_size"` // null when not measurable
	AllocatedKnown bool    `json:"allocated_known"`
	ProbeDir       string  `json:"probe_dir,omitempty"`
	Note           string  `json:"note,omitempty"`
	Detail         string  `json:"detail,omitempty"`
	Error          string  `json:"error,omitempty"`
}

type hardlinkReport struct {
	Status string `json:"status"`
	Error  string `json:"error,omitempty"`
	Detail string `json:"detail,omitempty"`
}

type freeSpaceReport struct {
	Status     string `json:"status"`
	Path       string `json:"path"`
	MeasuredAt string `json:"measured_at,omitempty"`
	FreeBytes  uint64 `json:"free_bytes"`
	TotalBytes uint64 `json:"total_bytes"`
	Error      string `json:"error,omitempty"`
}

type ikernelReport struct {
	Status         string `json:"status"`
	Path           string `json:"path"`
	Exists         bool   `json:"exists"`
	Size           int64  `json:"size"`
	Magic          string `json:"magic_hex,omitempty"`
	Format         string `json:"format"` // ELF, PE, Mach-O or unknown
	Arch           string `json:"arch,omitempty"`
	ExecutableBit  *bool  `json:"executable_bit"` // null where Unix permission bits do not apply
	HostCanExecute bool   `json:"host_can_execute"`
	Reason         string `json:"reason,omitempty"`
	Error          string `json:"error,omitempty"`
}

type firmwareMemberReport struct {
	Name        string `json:"name"`
	Path        string `json:"path"`
	Expected    int64  `json:"expected_bytes"`
	Present     bool   `json:"present"`
	Size        int64  `json:"size_bytes"`
	SizeMatches bool   `json:"size_matches"`
	Error       string `json:"error,omitempty"`
}

type firmwareReport struct {
	Status    string                 `json:"status"`
	Dir       string                 `json:"dir"`
	Device    string                 `json:"device"`
	Members   []firmwareMemberReport `json:"members"`
	PartFiles []string               `json:"part_files,omitempty"`
	Warning   string                 `json:"warning,omitempty"`
	Error     string                 `json:"error,omitempty"`
}

type rootMarkerReport struct {
	Name    string `json:"name"`
	Path    string `json:"path"`
	Present bool   `json:"present"`
}

type rootDiskReport struct {
	Path    string `json:"path"`
	Present bool   `json:"present"`
	Size    int64  `json:"size_bytes"`
	Magic   string `json:"magic_hex,omitempty"`
	IsNXSB  bool   `json:"is_nxsb"`
	Error   string `json:"error,omitempty"`
}

type rootReport struct {
	Status  string             `json:"status"`
	Dir     string             `json:"dir"`
	Markers []rootMarkerReport `json:"markers"`
	Disk    rootDiskReport     `json:"disk"`
	Error   string             `json:"error,omitempty"`
}

type commandReport struct {
	Name    string   `json:"name"`
	Status  string   `json:"status"`
	Reasons []string `json:"reasons"`
}

type doctorOptions struct {
	json     bool
	ikernel  string
	firmware string
	root     string
	data     string
}

func doctorCmd(args []string) error {
	return runDoctor(args, os.Stdout, os.Stderr)
}

// runDoctor parses the flags, gathers the report and writes it. Everything it may need
// from the host is probed; nothing under -firmware or -root is written.
func runDoctor(args []string, stdout, stderr io.Writer) error {
	fl := flag.NewFlagSet("doctor", flag.ContinueOnError)
	fl.SetOutput(stderr)
	o := doctorOptions{}
	fl.BoolVar(&o.json, "json", false, "write the report as JSON")
	fl.StringVar(&o.ikernel, "ikernel", "", "ikernel to inspect (executable format and whether this host can run it)")
	fl.StringVar(&o.firmware, "firmware", "", "firmware directory to inspect (the three downloaded members)")
	fl.StringVar(&o.root, "root", "", "prepared root to inspect (.system-volume, private/var/.data-volume, disks/disk0s1)")
	fl.StringVar(&o.data, "data", "", "directory on the data volume whose free space is reported (default: -root's parent, else -firmware, else the current directory)")
	if err := fl.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	if fl.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %s", strings.Join(fl.Args(), " "))
	}
	r := buildReport(o)
	if o.json {
		return writeDoctorJSON(stdout, r)
	}
	writeDoctorText(stdout, r)
	return nil
}

// buildReport runs every check. The order puts the cheap, always-on checks first.
func buildReport(o doctorOptions) report {
	var r report
	h := hostReport{
		OS:         runtime.GOOS,
		Arch:       runtime.GOARCH,
		GoVersion:  runtime.Version(),
		CGOEnabled: cgoStatus(),
	}
	if exe, err := os.Executable(); err != nil {
		h.ExecutableError = err.Error()
	} else {
		h.Executable = exe
	}
	r.Host = h

	dataPath := doctorDataPath(o)
	r.FreeSpace = probeFreeSpace(dataPath)

	// The capability probes need somewhere writable. Prefer the data volume (the file
	// system real extraction touches), then the current directory, then the system temp
	// directory; never the firmware or the root, which are read-only to the doctor.
	probeBase := pickProbeBase(probeBaseCandidates(o, dataPath))
	r.LZFSE = probeLZFSE()
	r.Symlink = probeSymlink(probeBase)
	r.Hardlink = probeHardlink(probeBase)
	r.Sparse = probeSparse(probeBase)

	if o.ikernel != "" {
		k := inspectIKernel(o.ikernel)
		r.IKernel = &k
	}
	if o.firmware != "" {
		f := inspectFirmware(o.firmware, firmwares[phoneDevice])
		r.Firmware = &f
	}
	if o.root != "" {
		rr := inspectRoot(o.root)
		r.Root = &rr
	}
	r.Commands = summarize(r)
	return r
}

// probeLZFSE is a real LZFSE round-trip through the cgo library fwprep links against:
// encode a deterministic payload and decode it back, comparing the bytes. Importing the
// package (or a successful build) is not evidence on its own.
func probeLZFSE() lzfseReport {
	payload := lzfsePayload()
	r := lzfseReport{Status: statusUnknown, InputBytes: len(payload)}
	compressed := lzfse.EncodeBuffer(payload)
	r.CompressedBytes = len(compressed)
	if len(compressed) == 0 {
		r.Status = statusUnsupported
		r.Error = "the LZFSE encoder returned no data"
		return r
	}
	decoded := lzfse.DecodeBuffer(compressed)
	r.OutputBytes = len(decoded)
	if !bytes.Equal(decoded, payload) {
		r.Status = statusUnsupported
		r.Error = fmt.Sprintf("round-trip mismatch: %d bytes in, %d bytes out", len(payload), len(decoded))
		return r
	}
	r.RoundTrip = true
	r.Status = statusSupported
	return r
}

// lzfsePayload is compressible, deterministic and long enough that a decoder that only
// copies the header cannot accidentally reproduce it.
func lzfsePayload() []byte {
	var b bytes.Buffer
	for i := 0; b.Len() < 2048; i++ {
		fmt.Fprintf(&b, "fwprep doctor: LZFSE round-trip line %d\n", i)
	}
	return b.Bytes()
}

// probeSymlink creates a temporary directory, a file in it, and a symbolic link to that
// file, then reads the file through the link. The exact error is reported when the host
// refuses, which is the usual outcome on Windows without Developer Mode.
func probeSymlink(base string) symlinkReport {
	r := symlinkReport{Status: statusUnknown}
	dir, err := os.MkdirTemp(base, "fwprep-doctor-symlink-")
	if err != nil {
		r.Error = fmt.Sprintf("create probe directory: %v", err)
		return r
	}
	defer os.RemoveAll(dir)

	const content = "fwprep doctor\n"
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, []byte(content), 0o600); err != nil {
		r.Error = fmt.Sprintf("create link target: %v", err)
		return r
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink("target", link); err != nil {
		r.Status = statusUnsupported
		r.Error = err.Error()
		var errno syscall.Errno
		if errors.As(err, &errno) {
			r.Errno = int(errno)
		}
		if runtime.GOOS == "windows" {
			if r.Errno == winErrorPrivilegeNotHeld {
				r.Hint = "Windows needs Developer Mode or the SeCreateSymbolicLinkPrivilege (an elevated administrator) to create symbolic links"
			} else {
				r.Hint = "Windows can create symbolic links only with Developer Mode or SeCreateSymbolicLinkPrivilege"
			}
		}
		return r
	}
	info, err := os.Lstat(link)
	if err != nil {
		r.Error = fmt.Sprintf("stat the new symbolic link: %v", err)
		return r
	}
	if info.Mode()&os.ModeSymlink == 0 {
		r.Status = statusUnsupported
		r.Detail = "the host created a file but it is not a symbolic link"
		return r
	}
	got, err := os.ReadFile(link)
	if err != nil {
		r.Error = fmt.Sprintf("read through the new symbolic link: %v", err)
		return r
	}
	if string(got) != content {
		r.Status = statusUnsupported
		r.Detail = "reading through the new symbolic link returned the wrong bytes"
		return r
	}
	r.Status = statusSupported
	r.Detail = "created a symbolic link and read its target through it"
	return r
}

// probeSparse creates a temporary file, sets the sparse attribute (Windows) or relies on
// truncate(2) leaving holes (Unix), extends it to 1 GiB, and compares its logical size with
// the bytes the file system actually allocated. Allocation is reported as unknown when the
// platform cannot measure it, never guessed from the logical size.
func probeSparse(preferred string) sparseReport {
	r := sparseReport{Status: statusUnknown}
	dir, err := os.MkdirTemp(preferred, "fwprep-doctor-sparse-")
	if err != nil && preferred != "" {
		first := err
		dir, err = os.MkdirTemp("", "fwprep-doctor-sparse-")
		if err == nil {
			r.Note = fmt.Sprintf("could not create a probe under %s (%v); measured on the system temp volume instead", preferred, first)
		}
	}
	if err != nil {
		r.Error = fmt.Sprintf("create probe directory: %v", err)
		return r
	}
	defer os.RemoveAll(dir)
	r.ProbeDir = dir

	path := filepath.Join(dir, "sparse.bin")
	f, err := os.Create(path)
	if err != nil {
		r.Error = fmt.Sprintf("create probe file: %v", err)
		return r
	}
	if err := setSparse(f); err != nil {
		f.Close()
		r.Status = statusUnsupported
		r.Error = fmt.Sprintf("set the sparse attribute: %v", err)
		return r
	}
	if err := f.Truncate(doctorSparseSize); err != nil {
		f.Close()
		r.Error = fmt.Sprintf("extend the probe file to 1 GiB: %v", err)
		return r
	}
	if err := f.Close(); err != nil {
		r.Error = fmt.Sprintf("close the probe file: %v", err)
		return r
	}
	r.LogicalSize = doctorSparseSize

	allocated, ok := allocatedSize(path)
	if !ok {
		r.Status = statusUnknown
		r.Detail = "allocated size is not measurable on this platform or file system"
		return r
	}
	r.AllocatedKnown = true
	r.AllocatedSize = &allocated
	if allocated*2 < uint64(doctorSparseSize) {
		r.Status = statusSupported
		r.Detail = fmt.Sprintf("the file system allocated %s for a %s file", humanBytes(allocated), humanBytes(uint64(doctorSparseSize)))
		return r
	}
	r.Status = statusUnsupported
	r.Detail = fmt.Sprintf("the file system allocated %s for a %s file, so it does not store holes", humanBytes(allocated), humanBytes(uint64(doctorSparseSize)))
	return r
}

// probeHardlink creates a file and a hard link to it, then checks that both names are the
// same file and that reading the link returns the original bytes.
func probeHardlink(base string) hardlinkReport {
	r := hardlinkReport{Status: statusUnknown}
	dir, err := os.MkdirTemp(base, "fwprep-doctor-hardlink-")
	if err != nil {
		r.Error = fmt.Sprintf("create probe directory: %v", err)
		return r
	}
	defer os.RemoveAll(dir)

	const content = "fwprep doctor\n"
	first := filepath.Join(dir, "first")
	if err := os.WriteFile(first, []byte(content), 0o600); err != nil {
		r.Error = fmt.Sprintf("create probe file: %v", err)
		return r
	}
	second := filepath.Join(dir, "second")
	if err := os.Link(first, second); err != nil {
		r.Status = statusUnsupported
		r.Error = err.Error()
		return r
	}
	a, err := os.Stat(first)
	if err != nil {
		r.Error = fmt.Sprintf("stat the original file: %v", err)
		return r
	}
	b, err := os.Stat(second)
	if err != nil {
		r.Error = fmt.Sprintf("stat the hard link: %v", err)
		return r
	}
	if !os.SameFile(a, b) {
		r.Status = statusUnsupported
		r.Detail = "the host created a second file rather than a hard link"
		return r
	}
	got, err := os.ReadFile(second)
	if err != nil {
		r.Error = fmt.Sprintf("read the hard link: %v", err)
		return r
	}
	if string(got) != content {
		r.Status = statusUnsupported
		r.Detail = "reading the hard link returned the wrong bytes"
		return r
	}
	r.Status = statusSupported
	r.Detail = "created a hard link and read the file through it"
	return r
}

// probeFreeSpace reports the space available to the caller on the volume that holds the
// data directory. When the directory does not exist yet, the closest existing ancestor is
// measured and recorded, so a not-yet-created root still gets a useful answer.
func probeFreeSpace(path string) freeSpaceReport {
	abs, err := filepath.Abs(path)
	if err != nil {
		return freeSpaceReport{Status: statusUnknown, Path: path, Error: err.Error()}
	}
	r := freeSpaceReport{Status: statusUnknown, Path: abs}
	probe := abs
	if info, err := os.Stat(probe); err != nil || !info.IsDir() {
		if ancestor := nearestExistingDir(probe); ancestor != probe {
			probe = ancestor
			r.MeasuredAt = probe
		}
	}
	free, total, err := dataVolumeFree(probe)
	if err != nil {
		r.Error = err.Error()
		return r
	}
	if total == 0 {
		r.Error = "the file system reports a total size of zero"
		return r
	}
	r.FreeBytes, r.TotalBytes = free, total
	r.Status = statusSupported
	return r
}

// inspectIKernel reads the binary's header, decides its format and architecture, and asks
// whether this host can execute that format. A Linux ELF on Windows is present and valid
// but not executable here, which is exactly what the data step must know.
func inspectIKernel(path string) ikernelReport {
	r := ikernelReport{Status: statusUnknown, Path: path, Format: "unknown"}
	info, err := os.Stat(path)
	if err != nil {
		r.Status = statusUnsupported
		if os.IsNotExist(err) {
			r.Error = "the file does not exist"
		} else {
			r.Error = err.Error()
		}
		return r
	}
	r.Exists = true
	if !info.Mode().IsRegular() {
		r.Status = statusUnsupported
		r.Error = "not a regular file"
		return r
	}
	r.Size = info.Size()
	if runtime.GOOS != "windows" {
		bit := info.Mode().Perm()&0o111 != 0
		r.ExecutableBit = &bit
	}
	f, err := os.Open(path)
	if err != nil {
		r.Error = err.Error()
		return r
	}
	defer f.Close()
	header := make([]byte, 4096)
	n, err := f.ReadAt(header, 0)
	if err != nil && err != io.EOF {
		r.Error = fmt.Sprintf("read the header: %v", err)
		return r
	}
	r.Format, r.Arch, r.Magic = detectBinary(header[:n])
	r.HostCanExecute, r.Reason = hostCanExecute(r.Format, r.Arch)
	switch {
	case r.Format == "unknown":
		r.Status = statusUnknown
	case r.HostCanExecute:
		r.Status = statusSupported
	default:
		r.Status = statusUnsupported
	}
	return r
}

// detectBinary recognizes the formats fwprep's ikernel could plausibly be in and the
// architecture each header names. It never executes the file.
func detectBinary(b []byte) (format, arch, magic string) {
	if len(b) < 4 {
		if len(b) > 0 {
			magic = fmt.Sprintf("% x", b)
		}
		return "unknown", "", magic
	}
	magic = fmt.Sprintf("% x", b[:4])
	switch {
	case bytes.Equal(b[:4], []byte{0x7f, 'E', 'L', 'F'}):
		return "ELF", elfArch(b), magic
	case b[0] == 'M' && b[1] == 'Z':
		return "PE", peArch(b), magic
	case machoMagic(binary.BigEndian.Uint32(b)):
		return "Mach-O", machoArch(b), magic
	}
	return "unknown", "", magic
}

func elfArch(b []byte) string {
	if len(b) < 20 {
		return ""
	}
	var machine uint16
	switch b[5] {
	case 1:
		machine = binary.LittleEndian.Uint16(b[18:])
	case 2:
		machine = binary.BigEndian.Uint16(b[18:])
	default:
		return ""
	}
	switch machine {
	case 0x03:
		return "386"
	case 0x28:
		return "arm"
	case 0x3e:
		return "amd64"
	case 0xb7:
		return "arm64"
	case 0xf3:
		return "riscv64"
	case 0x102:
		return "loong64"
	}
	return ""
}

func peArch(b []byte) string {
	if len(b) < 0x40 {
		return ""
	}
	off := int(binary.LittleEndian.Uint32(b[0x3c:]))
	if off < 0 || off+6 > len(b) {
		return ""
	}
	if !bytes.Equal(b[off:off+4], []byte{'P', 'E', 0, 0}) {
		return ""
	}
	switch binary.LittleEndian.Uint16(b[off+4:]) {
	case 0x014c:
		return "386"
	case 0x01c0, 0x01c4:
		return "arm"
	case 0x8664:
		return "amd64"
	case 0xaa64:
		return "arm64"
	}
	return ""
}

func machoMagic(m uint32) bool {
	switch m {
	case 0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe,
		0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca:
		return true
	}
	return false
}

func machoArch(b []byte) string {
	if len(b) < 8 {
		return ""
	}
	var cpu uint32
	switch binary.BigEndian.Uint32(b) {
	case 0xfeedface, 0xfeedfacf:
		cpu = binary.BigEndian.Uint32(b[4:])
	case 0xcefaedfe, 0xcffaedfe:
		cpu = binary.LittleEndian.Uint32(b[4:])
	case 0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca:
		// A universal binary: the slices would each have to be inspected.
		return "universal"
	default:
		return ""
	}
	switch cpu {
	case 7:
		return "386"
	case 0x01000007:
		return "amd64"
	case 12:
		return "arm"
	case 0x0100000c:
		return "arm64"
	}
	return ""
}

func hostCanExecute(format, arch string) (bool, string) {
	return hostCanExecuteFor(format, arch, runtime.GOOS, runtime.GOARCH)
}

// hostCanExecuteFor is the platform-independent part of the host-execution decision, so
// the tests can check every host. "Executable bit" is separate: a file can be +x and
// still be the wrong format or architecture.
func hostCanExecuteFor(format, arch, goos, goarch string) (bool, string) {
	if format == "unknown" || format == "" {
		return false, "unrecognized binary format"
	}
	if arch == "" {
		return false, "the binary's architecture could not be read from its header"
	}
	if arch == "universal" {
		return false, "a universal Mach-O's slices were not enumerated"
	}
	switch format {
	case "ELF":
		if goos != "linux" && goos != "android" {
			if goos == "windows" {
				return false, "Windows cannot execute Linux ELF binaries natively; run fwprep inside WSL2 (ARM64) or a QEMU ARM64 Linux VM"
			}
			return false, fmt.Sprintf("%s cannot execute Linux ELF binaries natively", goos)
		}
		if arch != goarch {
			return false, fmt.Sprintf("the binary is a Linux %s ELF; this host is %s", arch, goarch)
		}
		return true, fmt.Sprintf("a Linux %s ELF runs natively on %s/%s", arch, goos, goarch)
	case "PE":
		if goos != "windows" {
			return false, "only Windows can execute PE binaries natively"
		}
		if arch != goarch {
			return false, fmt.Sprintf("the binary is a Windows %s PE; this host is %s", arch, goarch)
		}
		return true, fmt.Sprintf("a Windows %s PE runs natively on %s/%s", arch, goos, goarch)
	case "Mach-O":
		if goos != "darwin" {
			return false, "only macOS can execute Mach-O binaries natively"
		}
		if arch != goarch {
			return false, fmt.Sprintf("the binary is a %s Mach-O; this host is %s", arch, goarch)
		}
		return true, fmt.Sprintf("a %s Mach-O runs natively on %s/%s", arch, goos, goarch)
	}
	return false, "unrecognized binary format"
}

// inspectFirmware checks the three members install reads, their exact expected sizes, and
// warns about interrupted downloads (.part and .part.chunks files). It only stats paths.
func inspectFirmware(dir string, fw firmwareSet) firmwareReport {
	r := firmwareReport{Status: statusUnknown, Dir: dir, Device: phoneDevice}
	abs, err := filepath.Abs(dir)
	if err != nil {
		r.Dir = dir
		r.Error = err.Error()
		return r
	}
	r.Dir = abs
	info, err := os.Stat(abs)
	usable := err == nil && info.IsDir()
	if err != nil {
		r.Status = statusUnsupported
		if os.IsNotExist(err) {
			r.Error = "the directory does not exist"
		} else {
			r.Error = err.Error()
		}
	} else if !info.IsDir() {
		r.Status = statusUnsupported
		r.Error = "not a directory"
	}
	expected := []struct {
		name string
		size uint64
	}{
		{fw.systemImage, fw.systemSize},
		{fw.cryptexImage, fw.cryptexSize},
		{fw.deviceTree, fw.deviceTreeSize},
	}
	for _, e := range expected {
		if e.name == "" {
			continue
		}
		m := firmwareMemberReport{Name: e.name, Path: filepath.Join(abs, e.name), Expected: int64(e.size)}
		if info, err := os.Stat(m.Path); err == nil {
			m.Present = true
			m.Size = info.Size()
			m.SizeMatches = m.Size == m.Expected
		} else if !os.IsNotExist(err) {
			m.Error = err.Error()
		}
		r.Members = append(r.Members, m)
	}
	if usable {
		entries, err := os.ReadDir(abs)
		if err == nil {
			for _, e := range entries {
				name := e.Name()
				if strings.HasSuffix(name, ".part") || strings.HasSuffix(name, ".part.chunks") {
					r.PartFiles = append(r.PartFiles, name)
				}
			}
			sort.Strings(r.PartFiles)
		}
	}
	if len(r.PartFiles) > 0 {
		r.Warning = "partial download files are present: " + strings.Join(r.PartFiles, ", ")
	}
	complete := usable
	for _, m := range r.Members {
		if !m.Present || !m.SizeMatches {
			complete = false
		}
	}
	if complete {
		r.Status = statusSupported
	} else {
		r.Status = statusUnsupported
	}
	return r
}

// inspectRoot checks what marks a prepared root and the disk image beside it. disks/disk0s1
// lives next to the root (data.go's makeDisk creates it there), and its APFS superblock
// magic is read at offset 32, where makeDisk verifies it.
func inspectRoot(dir string) rootReport {
	r := rootReport{Status: statusUnknown, Dir: dir}
	abs, err := filepath.Abs(dir)
	if err != nil {
		r.Error = err.Error()
	} else {
		r.Dir = abs
	}
	exists := false
	if info, err := os.Stat(r.Dir); err != nil {
		r.Status = statusUnsupported
		if os.IsNotExist(err) {
			r.Error = "the directory does not exist"
		} else {
			r.Error = err.Error()
		}
	} else if !info.IsDir() {
		r.Status = statusUnsupported
		r.Error = "not a directory"
	} else {
		exists = true
	}
	markers := []string{".system-volume", "private/var/.data-volume"}
	allPresent := true
	for _, name := range markers {
		m := rootMarkerReport{Name: name, Path: filepath.Join(r.Dir, name)}
		if _, err := os.Stat(m.Path); err == nil {
			m.Present = true
		} else {
			allPresent = false
		}
		r.Markers = append(r.Markers, m)
	}
	r.Disk.Path = filepath.Join(filepath.Dir(r.Dir), "disks", "disk0s1")
	if info, err := os.Stat(r.Disk.Path); err == nil {
		r.Disk.Present = true
		r.Disk.Size = info.Size()
		if f, err := os.Open(r.Disk.Path); err == nil {
			magic := make([]byte, 4)
			n, err := f.ReadAt(magic, apfsNXSBOffset)
			f.Close()
			switch {
			case err == nil && n == 4:
				r.Disk.Magic = fmt.Sprintf("% x", magic)
				r.Disk.IsNXSB = string(magic) == "NXSB"
			case err != nil && err != io.EOF:
				r.Disk.Error = err.Error()
			default:
				r.Disk.Error = fmt.Sprintf("the file is shorter than %d bytes", apfsNXSBOffset+4)
			}
		} else {
			r.Disk.Error = err.Error()
		}
	} else if !os.IsNotExist(err) {
		r.Disk.Error = err.Error()
	}
	if exists && allPresent {
		r.Status = statusSupported
	} else {
		r.Status = statusUnsupported
	}
	return r
}

// apfsNXSBOffset is where makeDisk (data.go) reads the NXSB magic of the disk image.
const apfsNXSBOffset = 32

// summarize turns the individual checks into the answer the launcher actually needs:
// which subcommands can run natively here, and why not when they cannot.
func summarize(r report) []commandReport {
	return []commandReport{
		installVerdict(r),
		{
			Name:    "cache",
			Status:  statusSupported,
			Reasons: []string{"reads, patches and memory-maps cache files; needs no symlinks, ikernel or LZFSE"},
		},
		registryVerdict(r),
		dataVerdict(r),
		{
			Name:    "job",
			Status:  statusSupported,
			Reasons: []string{"writes launchd plists under the root; pure file I/O with no symlinks or ikernel"},
		},
		lsVerdict(r),
		extractVerdict(r),
	}
}

func installVerdict(r report) commandReport {
	v := &verdict{}
	switch r.LZFSE.Status {
	case statusSupported:
		v.ok("LZFSE round-trip works, so the AEA firmware images can be decrypted")
	case statusUnsupported:
		v.block("LZFSE round-trip failed (%s); the AEA firmware images cannot be decrypted", orNoDetail(r.LZFSE.Error))
	default:
		v.unsure("LZFSE was not exercised; the AEA firmware images cannot be decrypted without it")
	}
	switch r.Symlink.Status {
	case statusSupported:
		v.ok("symbolic links can be created")
	case statusUnsupported:
		v.block("symbolic links cannot be created (%s); the System volume contains them", orNoDetail(r.Symlink.Error))
	default:
		v.unsure("symbolic-link support could not be established (%s)", orNoDetail(r.Symlink.Error))
	}
	switch r.Sparse.Status {
	case statusSupported:
		v.ok("sparse files work, so disks/disk0s1 can be 128 GiB without occupying 128 GiB")
	case statusUnsupported:
		v.block("sparse files do not work (%s); disks/disk0s1 is a 128 GiB sparse image", orNoDetail(r.Sparse.Detail))
	default:
		v.unsure("sparse-file support is unknown; disks/disk0s1 is a 128 GiB sparse image")
	}
	switch {
	case r.IKernel == nil:
		v.unsure("ikernel not checked: pass -ikernel PATH (install runs its newfs_apfs)")
	case r.IKernel.Status == statusSupported:
		v.ok("ikernel can run on this host: %s", r.IKernel.Reason)
	case r.IKernel.Status == statusUnsupported:
		v.block("ikernel cannot run on this host: %s", details(r.IKernel.Reason, r.IKernel.Error))
	default:
		v.unsure("ikernel could not be inspected: %s", orNoDetail(r.IKernel.Error))
	}
	switch {
	case r.Firmware == nil:
		v.unsure("firmware not checked: pass -firmware DIR")
	case r.Firmware.Status == statusSupported:
		v.ok("all three firmware members are present with their expected sizes")
	case r.Firmware.Status == statusUnsupported:
		v.block("firmware is incomplete at %s%s", r.Firmware.Dir, detailSuffix(r.Firmware.Error))
	default:
		v.unsure("firmware could not be checked: %s", orNoDetail(r.Firmware.Error))
	}
	if r.FreeSpace.Status == statusSupported {
		if r.Firmware != nil {
			var need uint64
			for _, m := range r.Firmware.Members {
				if m.Expected > 0 {
					need += uint64(m.Expected)
				}
			}
			if need > 0 && r.FreeSpace.FreeBytes < need {
				v.block("not enough free space on the data volume: %s free, %s needed", humanBytes(r.FreeSpace.FreeBytes), humanBytes(need))
			} else if need > 0 {
				v.ok("free space on the data volume is sufficient (%s free)", humanBytes(r.FreeSpace.FreeBytes))
			}
		}
	} else {
		v.unsure("free space on the data volume is unknown: %s", orNoDetail(r.FreeSpace.Error))
	}
	return v.command("install")
}

func registryVerdict(r report) commandReport {
	v := &verdict{}
	switch r.LZFSE.Status {
	case statusSupported:
		v.ok("the DeviceTree's LZFSE payload can be decoded; registry.bin is written with pure file I/O")
	case statusUnsupported:
		v.block("the DeviceTree payload is LZFSE-compressed and LZFSE failed: %s", orNoDetail(r.LZFSE.Error))
	default:
		v.unsure("LZFSE was not exercised; the DeviceTree payload cannot be decoded without it")
	}
	return v.command("registry")
}

func dataVerdict(r report) commandReport {
	v := &verdict{}
	switch r.Symlink.Status {
	case statusSupported:
		v.ok("symbolic links can be created (private/var/db/timezone/localtime)")
	case statusUnsupported:
		v.block("symbolic links cannot be created (%s); prepareData creates private/var/db/timezone/localtime", orNoDetail(r.Symlink.Error))
	default:
		v.unsure("symbolic-link support could not be established (%s)", orNoDetail(r.Symlink.Error))
	}
	diskReady := r.Root != nil && r.Root.Disk.Present && r.Root.Disk.IsNXSB
	if diskReady {
		v.ok("disks/disk0s1 already holds a formatted APFS image, so ikernel is not needed")
	} else {
		switch {
		case r.Root == nil:
			v.unsure("root not checked: pass -root DIR to see whether disks/disk0s1 already exists")
		case r.Root.Disk.Present && !r.Root.Disk.IsNXSB:
			v.unsure("the existing disks/disk0s1 does not start with NXSB (%s); ikernel would be needed", orNoDetail(r.Root.Disk.Error))
		}
		switch {
		case r.IKernel == nil:
			v.unsure("ikernel not checked: pass -ikernel PATH (it formats a missing disks/disk0s1)")
		case r.IKernel.Status == statusSupported:
			v.ok("ikernel can run on this host: %s", r.IKernel.Reason)
		case r.IKernel.Status == statusUnsupported:
			v.block("ikernel cannot run on this host, so a missing disks/disk0s1 cannot be formatted: %s", details(r.IKernel.Reason, r.IKernel.Error))
		default:
			v.unsure("ikernel could not be inspected: %s", orNoDetail(r.IKernel.Error))
		}
		switch r.Sparse.Status {
		case statusSupported:
			v.ok("sparse files work for a new 128 GiB disks/disk0s1")
		case statusUnsupported:
			v.block("sparse files do not work (%s); a new disks/disk0s1 is a 128 GiB sparse image", orNoDetail(r.Sparse.Detail))
		default:
			v.unsure("sparse-file support is unknown; a new disks/disk0s1 is a 128 GiB sparse image")
		}
	}
	return v.command("data")
}

func lsVerdict(r report) commandReport {
	v := &verdict{}
	switch r.LZFSE.Status {
	case statusSupported:
		v.ok("reads APFS, and decrypts AEA firmware images with a working LZFSE round-trip")
	case statusUnsupported:
		v.unsure("plain APFS images can be listed, but AEA firmware images cannot be decrypted: LZFSE failed (%s)", orNoDetail(r.LZFSE.Error))
	default:
		v.unsure("LZFSE was not exercised; AEA firmware images may not be readable")
	}
	return v.command("ls")
}

func extractVerdict(r report) commandReport {
	v := &verdict{}
	switch r.Symlink.Status {
	case statusSupported:
		v.ok("symbolic links can be created, so the APFS symbolic links extract")
	case statusUnsupported:
		v.block("APFS symbolic links cannot be created (%s)", orNoDetail(r.Symlink.Error))
	default:
		v.unsure("symbolic-link support could not be established (%s)", orNoDetail(r.Symlink.Error))
	}
	switch r.LZFSE.Status {
	case statusSupported:
		v.ok("AEA firmware images can be decrypted")
	case statusUnsupported:
		v.unsure("plain APFS images can be extracted, but AEA firmware images cannot: LZFSE failed (%s)", orNoDetail(r.LZFSE.Error))
	default:
		v.unsure("LZFSE was not exercised; AEA firmware images may not be extractable")
	}
	if r.Hardlink.Status == statusUnsupported {
		v.ok("hard links are refused, but extraction falls back to copying the file")
	}
	return v.command("extract")
}

// verdict accumulates reasons and the worst status among them.
type verdict struct {
	reasons     []string
	unsupported bool
	unknown     bool
}

func (v *verdict) block(format string, args ...any) {
	v.unsupported = true
	v.reasons = append(v.reasons, fmt.Sprintf(format, args...))
}

func (v *verdict) unsure(format string, args ...any) {
	v.unknown = true
	v.reasons = append(v.reasons, fmt.Sprintf(format, args...))
}

func (v *verdict) ok(format string, args ...any) {
	v.reasons = append(v.reasons, fmt.Sprintf(format, args...))
}

func (v *verdict) command(name string) commandReport {
	status := statusSupported
	switch {
	case v.unsupported:
		status = statusUnsupported
	case v.unknown:
		status = statusUnknown
	}
	if len(v.reasons) == 0 {
		v.reasons = []string{"all checks passed"}
	}
	return commandReport{Name: name, Status: status, Reasons: v.reasons}
}

// writeDoctorJSON writes the machine-readable report and nothing else to w.
func writeDoctorJSON(w io.Writer, r report) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(r)
}

// writeDoctorText writes the human-readable report. Each check shows its status in the
// same three words the JSON uses, so the two outputs cannot drift apart.
func writeDoctorText(w io.Writer, r report) {
	fmt.Fprintln(w, "fwprep doctor: read-only capability report for preparing firmware")
	fmt.Fprintln(w, "nothing in the firmware directory or the root is modified; probe files are temporary")

	fmt.Fprintln(w, "\nhost")
	field(w, "os", "%s", r.Host.OS)
	field(w, "arch", "%s", r.Host.Arch)
	field(w, "go", "%s", r.Host.GoVersion)
	field(w, "cgo", "%s", r.Host.CGOEnabled)
	if r.Host.Executable != "" {
		field(w, "executable", "%s", r.Host.Executable)
	}
	if r.Host.ExecutableError != "" {
		field(w, "executable", "unknown (%s)", r.Host.ExecutableError)
	}

	fmt.Fprintln(w, "\nlzfse (cgo, github.com/blacktop/lzfse-cgo)")
	field(w, "status", "%s", r.LZFSE.Status)
	switch {
	case r.LZFSE.RoundTrip:
		field(w, "round-trip", "%d bytes -> %d compressed -> %d bytes, identical", r.LZFSE.InputBytes, r.LZFSE.CompressedBytes, r.LZFSE.OutputBytes)
	case r.LZFSE.Error != "":
		field(w, "error", "%s", r.LZFSE.Error)
	default:
		field(w, "detail", "not exercised")
	}

	fmt.Fprintln(w, "\nsymlink")
	field(w, "status", "%s", r.Symlink.Status)
	if r.Symlink.Error != "" {
		field(w, "error", "%s", r.Symlink.Error)
	}
	if r.Symlink.Errno != 0 {
		field(w, "errno", "%d", r.Symlink.Errno)
	}
	if r.Symlink.Hint != "" {
		field(w, "hint", "%s", r.Symlink.Hint)
	}
	if r.Symlink.Detail != "" {
		field(w, "detail", "%s", r.Symlink.Detail)
	}

	fmt.Fprintln(w, "\nsparse files")
	field(w, "status", "%s", r.Sparse.Status)
	if r.Sparse.ProbeDir != "" {
		field(w, "probe", "%s", r.Sparse.ProbeDir)
	}
	if r.Sparse.LogicalSize > 0 {
		field(w, "logical", "%s", humanBytes(uint64(r.Sparse.LogicalSize)))
	}
	if r.Sparse.AllocatedKnown && r.Sparse.AllocatedSize != nil {
		field(w, "allocated", "%s", humanBytes(*r.Sparse.AllocatedSize))
	} else {
		field(w, "allocated", "unknown (not measurable)")
	}
	if r.Sparse.Detail != "" {
		field(w, "detail", "%s", r.Sparse.Detail)
	}
	if r.Sparse.Note != "" {
		field(w, "note", "%s", r.Sparse.Note)
	}
	if r.Sparse.Error != "" {
		field(w, "error", "%s", r.Sparse.Error)
	}

	fmt.Fprintln(w, "\nhardlink")
	field(w, "status", "%s", r.Hardlink.Status)
	if r.Hardlink.Error != "" {
		field(w, "error", "%s", r.Hardlink.Error)
	}
	if r.Hardlink.Detail != "" {
		field(w, "detail", "%s", r.Hardlink.Detail)
	}

	fmt.Fprintln(w, "\nfree space (data volume)")
	field(w, "status", "%s", r.FreeSpace.Status)
	field(w, "path", "%s", r.FreeSpace.Path)
	if r.FreeSpace.MeasuredAt != "" {
		field(w, "measured at", "%s (the requested path does not exist yet)", r.FreeSpace.MeasuredAt)
	}
	if r.FreeSpace.Status == statusSupported {
		field(w, "free", "%s", humanBytes(r.FreeSpace.FreeBytes))
		field(w, "total", "%s", humanBytes(r.FreeSpace.TotalBytes))
	}
	if r.FreeSpace.Error != "" {
		field(w, "error", "%s", r.FreeSpace.Error)
	}

	writeIKernelText(w, r.IKernel)
	writeFirmwareText(w, r.Firmware)
	writeRootText(w, r.Root)
	writeCommandsText(w, r)
}

func writeIKernelText(w io.Writer, k *ikernelReport) {
	fmt.Fprintln(w, "\nikernel")
	if k == nil {
		fmt.Fprintln(w, "  not checked (pass -ikernel PATH)")
		return
	}
	field(w, "path", "%s", k.Path)
	field(w, "status", "%s", k.Status)
	if k.Exists {
		field(w, "size", "%s", humanBytes(uint64(k.Size)))
		field(w, "format", "%s", k.Format)
		if k.Arch != "" {
			field(w, "arch", "%s", k.Arch)
		}
		if k.Magic != "" {
			field(w, "magic", "%s", k.Magic)
		}
		if k.ExecutableBit == nil {
			field(w, "exec bit", "not applicable (this host has no Unix permission bits)")
		} else {
			field(w, "exec bit", "%s", yesNo(*k.ExecutableBit))
		}
		field(w, "host can run", "%s", yesNo(k.HostCanExecute))
	}
	if k.Reason != "" {
		field(w, "reason", "%s", k.Reason)
	}
	if k.Error != "" {
		field(w, "error", "%s", k.Error)
	}
}

func writeFirmwareText(w io.Writer, f *firmwareReport) {
	fmt.Fprintln(w, "\nfirmware")
	if f == nil {
		fmt.Fprintln(w, "  not checked (pass -firmware DIR)")
		return
	}
	field(w, "dir", "%s", f.Dir)
	field(w, "device", "%s", f.Device)
	field(w, "status", "%s", f.Status)
	for _, m := range f.Members {
		switch {
		case !m.Present && m.Error != "":
			field(w, "member", "%-28s missing, and could not be inspected: %s", m.Name, m.Error)
		case !m.Present:
			field(w, "member", "%-28s missing (expected %s)", m.Name, humanBytes(uint64(m.Expected)))
		case m.SizeMatches:
			field(w, "member", "%-28s present, %s (exact)", m.Name, humanBytes(uint64(m.Size)))
		default:
			field(w, "member", "%-28s present, %s of an expected %s (mismatch)", m.Name, humanBytes(uint64(m.Size)), humanBytes(uint64(m.Expected)))
		}
	}
	if f.Warning != "" {
		field(w, "warning", "%s", f.Warning)
	}
	if f.Error != "" {
		field(w, "error", "%s", f.Error)
	}
}

func writeRootText(w io.Writer, r *rootReport) {
	fmt.Fprintln(w, "\nroot")
	if r == nil {
		fmt.Fprintln(w, "  not checked (pass -root DIR)")
		return
	}
	field(w, "dir", "%s", r.Dir)
	field(w, "status", "%s", r.Status)
	for _, m := range r.Markers {
		field(w, "marker", "%-28s %s", m.Name, presentWord(m.Present))
	}
	field(w, "disk", "%s", r.Disk.Path)
	field(w, "disk present", "%s", presentWord(r.Disk.Present))
	if r.Disk.Present {
		field(w, "disk size", "%s", humanBytes(uint64(r.Disk.Size)))
		if r.Disk.Magic != "" {
			field(w, "disk magic", "%s (%s)", r.Disk.Magic, nxSBBool(r.Disk.IsNXSB))
		}
	}
	if r.Disk.Error != "" {
		field(w, "disk error", "%s", r.Disk.Error)
	}
	if r.Error != "" {
		field(w, "error", "%s", r.Error)
	}
}

func writeCommandsText(w io.Writer, r report) {
	fmt.Fprintln(w, "\nsubcommands that can run natively here")
	supported := 0
	for _, c := range r.Commands {
		if c.Status == statusSupported {
			supported++
		}
		fmt.Fprintf(w, "  %-10s %s\n", c.Name, c.Status)
		for _, reason := range c.Reasons {
			fmt.Fprintf(w, "    - %s\n", reason)
		}
	}
	fmt.Fprintf(w, "\n%d of %d subcommands can run natively on %s/%s.\n",
		supported, len(r.Commands), r.Host.OS, r.Host.Arch)
}

// field prints one labeled line with a fixed label column.
func field(w io.Writer, key, format string, args ...any) {
	fmt.Fprintf(w, "  %-14s %s\n", key, fmt.Sprintf(format, args...))
}

func presentWord(present bool) string {
	if present {
		return "present"
	}
	return "missing"
}

func nxSBBool(ok bool) string {
	if ok {
		return "NXSB"
	}
	return "not NXSB"
}

func yesNo(b bool) string {
	if b {
		return "yes"
	}
	return "no"
}

func orNoDetail(s string) string {
	if strings.TrimSpace(s) == "" {
		return "no detail"
	}
	return s
}

// details joins the non-empty parts of a diagnostic (a reason and an error, usually) so a
// summary line never runs them together or shows a dangling separator.
func details(parts ...string) string {
	var kept []string
	for _, p := range parts {
		if strings.TrimSpace(p) != "" {
			kept = append(kept, p)
		}
	}
	if len(kept) == 0 {
		return "no detail"
	}
	return strings.Join(kept, ": ")
}

func detailSuffix(s string) string {
	if s == "" {
		return ""
	}
	return ": " + s
}

// humanBytes formats a byte count with its exact value, so a human and a machine see the
// same number.
func humanBytes(n uint64) string {
	if n < 1024 {
		return fmt.Sprintf("%d bytes", n)
	}
	units := []string{"KiB", "MiB", "GiB", "TiB", "PiB", "EiB"}
	f := float64(n)
	unit := -1
	for f >= 1024 && unit < len(units)-1 {
		f /= 1024
		unit++
	}
	return fmt.Sprintf("%.2f %s (%d bytes)", f, units[unit], n)
}

// cgoStatus reads the build settings the Go linker recorded. Importing the LZFSE package
// proves the tool was built with cgo, but the report states what the binary actually is.
func cgoStatus() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			if s.Key != "CGO_ENABLED" {
				continue
			}
			switch s.Value {
			case "1":
				return "enabled"
			case "0":
				return "disabled"
			}
		}
	}
	return "unknown"
}

// doctorDataPath picks the volume whose free space matters: the data directory if given,
// else the root's parent (where root, disks/ and fwprep-scratch live), else the firmware
// directory, else the current directory.
func doctorDataPath(o doctorOptions) string {
	switch {
	case o.data != "":
		return cleanAbs(o.data)
	case o.root != "":
		return cleanAbs(filepath.Dir(filepath.Clean(o.root)))
	case o.firmware != "":
		return cleanAbs(o.firmware)
	default:
		return cleanAbs(".")
	}
}

// probeBaseCandidates lists the directories a capability probe may use, in order of
// preference. Entries inside the firmware or the root are dropped: the doctor never
// creates anything there.
func probeBaseCandidates(o doctorOptions, dataPath string) []string {
	var out []string
	add := func(path string) {
		if path == "" {
			return
		}
		if (o.firmware != "" && pathWithin(path, o.firmware)) ||
			(o.root != "" && pathWithin(path, o.root)) {
			return
		}
		for _, have := range out {
			if have == path {
				return
			}
		}
		out = append(out, path)
	}
	add(nearestExistingDir(dataPath))
	add(cleanAbs("."))
	add(cleanAbs(os.TempDir()))
	return out
}

// pickProbeBase returns the first candidate that can actually host a directory, or ""
// when none can (the probes then report the real error).
func pickProbeBase(candidates []string) string {
	for _, base := range candidates {
		dir, err := os.MkdirTemp(base, "fwprep-doctor-base-")
		if err != nil {
			continue
		}
		os.Remove(dir)
		return base
	}
	return ""
}

func cleanAbs(path string) string {
	if abs, err := filepath.Abs(path); err == nil {
		return abs
	}
	return path
}

// nearestExistingDir returns path if it is an existing directory, else its closest
// existing directory ancestor (at worst a volume root).
func nearestExistingDir(path string) string {
	abs, err := filepath.Abs(path)
	if err != nil {
		return path
	}
	for p := abs; ; {
		if info, err := os.Stat(p); err == nil && info.IsDir() {
			return p
		}
		parent := filepath.Dir(p)
		if parent == p {
			return p
		}
		p = parent
	}
}

// pathWithin reports whether child is parent or lies below it. Both are made absolute
// first; it is used only to keep probes out of the read-only firmware and root.
func pathWithin(child, parent string) bool {
	c, err := filepath.Abs(child)
	if err != nil {
		return false
	}
	p, err := filepath.Abs(parent)
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(p, c)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)))
}
