// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
)

// syntheticELF builds just enough of an ELF header for detectBinary: the four magic
// bytes, the class/data fields, and e_machine at offset 18.
func syntheticELF(machine uint16, little bool) []byte {
	b := make([]byte, 20)
	copy(b, []byte{0x7f, 'E', 'L', 'F'})
	b[4] = 2 // 64-bit
	if little {
		b[5] = 1
		b[18] = byte(machine)
		b[19] = byte(machine >> 8)
	} else {
		b[5] = 2
		b[18] = byte(machine >> 8)
		b[19] = byte(machine)
	}
	return b
}

// syntheticPE builds a PE image with its signature at the conventional 0x80 offset.
func syntheticPE(machine uint16) []byte {
	b := make([]byte, 0x90)
	b[0], b[1] = 'M', 'Z'
	b[0x3c] = 0x80
	copy(b[0x80:], []byte{'P', 'E', 0, 0})
	b[0x84] = byte(machine)
	b[0x85] = byte(machine >> 8)
	return b
}

func TestDetectBinary(t *testing.T) {
	tests := []struct {
		name   string
		data   []byte
		format string
		arch   string
	}{
		{"ELF arm64", syntheticELF(0xb7, true), "ELF", "arm64"},
		{"ELF amd64", syntheticELF(0x3e, true), "ELF", "amd64"},
		{"ELF arm64 big endian", syntheticELF(0xb7, false), "ELF", "arm64"},
		{"PE amd64", syntheticPE(0x8664), "PE", "amd64"},
		{"Mach-O arm64", []byte{0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01}, "Mach-O", "arm64"},
		{"Mach-O amd64", []byte{0xcf, 0xfa, 0xed, 0xfe, 0x07, 0x00, 0x00, 0x01}, "Mach-O", "amd64"},
		{"Mach-O universal", []byte{0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x02}, "Mach-O", "universal"},
		{"unknown", []byte("NOPE and more"), "unknown", ""},
		{"short", []byte{0x7f, 'E'}, "unknown", ""},
		{"empty", nil, "unknown", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			format, arch, magic := detectBinary(tt.data)
			if format != tt.format || arch != tt.arch {
				t.Fatalf("detectBinary() = %q/%q, want %q/%q", format, arch, tt.format, tt.arch)
			}
			if len(tt.data) >= 4 && magic == "" {
				t.Error("magic is empty for a file with four or more bytes")
			}
		})
	}
}

func TestHostCanExecuteFor(t *testing.T) {
	tests := []struct {
		name     string
		format   string
		arch     string
		goos     string
		goarch   string
		want     bool
		contains string
	}{
		{"linux arm64 ELF on linux arm64", "ELF", "arm64", "linux", "arm64", true, "runs natively"},
		{"linux arm64 ELF on android arm64", "ELF", "arm64", "android", "arm64", true, "runs natively"},
		{"linux arm64 ELF on windows amd64", "ELF", "arm64", "windows", "amd64", false, "WSL2"},
		{"linux arm64 ELF on darwin arm64", "ELF", "arm64", "darwin", "arm64", false, "cannot execute Linux"},
		{"linux arm64 ELF on linux amd64", "ELF", "arm64", "linux", "amd64", false, "arm64"},
		{"windows amd64 PE on windows amd64", "PE", "amd64", "windows", "amd64", true, "runs natively"},
		{"windows arm64 PE on windows amd64", "PE", "arm64", "windows", "amd64", false, "arm64"},
		{"PE on linux", "PE", "amd64", "linux", "amd64", false, "only Windows"},
		{"arm64 Mach-O on darwin arm64", "Mach-O", "arm64", "darwin", "arm64", true, "runs natively"},
		{"arm64 Mach-O on linux arm64", "Mach-O", "arm64", "linux", "arm64", false, "only macOS"},
		{"unknown format", "unknown", "", "windows", "amd64", false, "unrecognized"},
		{"known format, no arch", "ELF", "", "linux", "arm64", false, "architecture"},
		{"universal Mach-O", "Mach-O", "universal", "darwin", "arm64", false, "universal"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, reason := hostCanExecuteFor(tt.format, tt.arch, tt.goos, tt.goarch)
			if got != tt.want {
				t.Fatalf("hostCanExecuteFor(%q, %q, %q, %q) = %v, want %v (%s)",
					tt.format, tt.arch, tt.goos, tt.goarch, got, tt.want, reason)
			}
			if !strings.Contains(reason, tt.contains) {
				t.Errorf("reason = %q, want it to contain %q", reason, tt.contains)
			}
		})
	}
}

func TestProbeLZFSE(t *testing.T) {
	r := probeLZFSE()
	if r.Status != statusSupported {
		t.Fatalf("status = %q (%s), want supported", r.Status, r.Error)
	}
	if !r.RoundTrip {
		t.Error("round_trip = false")
	}
	if r.InputBytes == 0 || r.CompressedBytes == 0 || r.OutputBytes != r.InputBytes {
		t.Errorf("round-trip sizes = %d -> %d -> %d", r.InputBytes, r.CompressedBytes, r.OutputBytes)
	}
	if r.CompressedBytes >= r.InputBytes {
		t.Errorf("compressed size %d is not smaller than input %d", r.CompressedBytes, r.InputBytes)
	}
}

// TestCapabilityProbes exercises the three filesystem probes in a caller-provided base
// directory. It does not assume a status: the same test must pass on Windows without
// symlink privilege and on a Unix host with it. It does require the probe to clean up.
func TestCapabilityProbes(t *testing.T) {
	probes := []struct {
		name string
		run  func(base string) (status, detail string)
	}{
		{"symlink", func(base string) (string, string) {
			r := probeSymlink(base)
			return r.Status, r.Detail + r.Error
		}},
		{"hardlink", func(base string) (string, string) {
			r := probeHardlink(base)
			return r.Status, r.Detail + r.Error
		}},
		{"sparse", func(base string) (string, string) {
			r := probeSparse(base)
			if r.Status == statusSupported && (!r.AllocatedKnown || r.AllocatedSize == nil) {
				return r.Status, "supported without a measured allocation"
			}
			return r.Status, r.Detail + r.Error
		}},
	}
	for _, p := range probes {
		t.Run(p.name, func(t *testing.T) {
			base := t.TempDir()
			status, detail := p.run(base)
			switch status {
			case statusSupported, statusUnsupported, statusUnknown:
			default:
				t.Fatalf("status = %q, outside the supported/unsupported/unknown vocabulary", status)
			}
			if status != statusSupported && strings.TrimSpace(detail) == "" {
				t.Error("a non-supported probe gave no error or detail")
			}
			left, err := os.ReadDir(base)
			if err != nil {
				t.Fatal(err)
			}
			if len(left) != 0 {
				t.Errorf("the probe left %d entries behind in its base directory", len(left))
			}
		})
	}
}

func TestProbeFreeSpace(t *testing.T) {
	dir := t.TempDir()
	r := probeFreeSpace(dir)
	if r.Status != statusSupported {
		t.Fatalf("status = %q (%s), want supported", r.Status, r.Error)
	}
	if r.TotalBytes == 0 {
		t.Error("total bytes = 0")
	}
	if r.FreeBytes > r.TotalBytes {
		t.Errorf("free %d > total %d", r.FreeBytes, r.TotalBytes)
	}
	if r.Path != dir {
		t.Errorf("path = %q, want the requested %q", r.Path, dir)
	}
}

func TestProbeFreeSpaceMissingPathMeasuresAncestor(t *testing.T) {
	base := t.TempDir()
	missing := filepath.Join(base, "not", "created", "yet")
	r := probeFreeSpace(missing)
	if r.Status != statusSupported {
		t.Fatalf("status = %q (%s), want supported through the ancestor", r.Status, r.Error)
	}
	if r.MeasuredAt != base {
		t.Errorf("measured_at = %q, want %q", r.MeasuredAt, base)
	}
}

func TestInspectIKernel(t *testing.T) {
	tests := []struct {
		name   string
		data   []byte
		setup  func(t *testing.T, dir string) string
		exists bool
		format string
		arch   string
		status string
	}{
		{
			name:   "arm64 ELF",
			data:   syntheticELF(0xb7, true),
			exists: true,
			format: "ELF",
			arch:   "arm64",
		},
		{
			name:   "amd64 PE",
			data:   syntheticPE(0x8664),
			exists: true,
			format: "PE",
			arch:   "amd64",
		},
		{
			name:   "unknown bytes",
			data:   []byte("not a recognized executable"),
			exists: true,
			format: "unknown",
			arch:   "",
			status: statusUnknown,
		},
		{
			name:   "missing",
			exists: false,
			status: statusUnsupported,
		},
		{
			name:   "directory",
			setup:  func(t *testing.T, dir string) string { return dir },
			exists: true,
			status: statusUnsupported,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "ikernel")
			if tt.setup != nil {
				path = tt.setup(t, dir)
			} else if tt.exists {
				if err := os.WriteFile(path, tt.data, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			r := inspectIKernel(path)
			if r.Exists != tt.exists {
				t.Fatalf("exists = %v, want %v", r.Exists, tt.exists)
			}
			if tt.format != "" {
				if r.Format != tt.format || r.Arch != tt.arch {
					t.Errorf("format/arch = %q/%q, want %q/%q", r.Format, r.Arch, tt.format, tt.arch)
				}
			}
			if tt.status != "" && r.Status != tt.status {
				t.Errorf("status = %q, want %q (%s)", r.Status, tt.status, r.Error)
			}
			if tt.exists && tt.format != "" && tt.format != "unknown" {
				want, _ := hostCanExecute(tt.format, tt.arch)
				if r.HostCanExecute != want {
					t.Errorf("host_can_execute = %v, want %v", r.HostCanExecute, want)
				}
				if want && r.Status != statusSupported {
					t.Errorf("status = %q for an executable format", r.Status)
				}
				if !want && r.Status != statusUnsupported {
					t.Errorf("status = %q for a format this host cannot run", r.Status)
				}
				if runtime.GOOS == "windows" && r.ExecutableBit != nil {
					t.Error("executable_bit is set on Windows, where Unix permission bits do not apply")
				}
				if runtime.GOOS != "windows" && (r.ExecutableBit == nil || !*r.ExecutableBit) {
					t.Error("executable_bit is not set for a 0755 file on a Unix host")
				}
			}
		})
	}
}

func TestInspectFirmware(t *testing.T) {
	fw := firmwareSet{
		systemImage: "sys.aea", systemSize: 100,
		cryptexImage: "cry.aea", cryptexSize: 50,
		deviceTree: "dt.im4p", deviceTreeSize: 10,
	}
	tests := []struct {
		name      string
		files     map[string]int
		missing   bool
		want      string
		partCount int
	}{
		{
			name:  "complete",
			files: map[string]int{"sys.aea": 100, "cry.aea": 50, "dt.im4p": 10},
			want:  statusSupported,
		},
		{
			name:  "one missing",
			files: map[string]int{"sys.aea": 100, "dt.im4p": 10},
			want:  statusUnsupported,
		},
		{
			name:  "wrong size",
			files: map[string]int{"sys.aea": 99, "cry.aea": 50, "dt.im4p": 10},
			want:  statusUnsupported,
		},
		{
			name:      "partial download",
			files:     map[string]int{"sys.aea": 100, "cry.aea": 50, "dt.im4p": 10, "sys.aea.part": 7, "sys.aea.part.chunks": 3},
			want:      statusSupported,
			partCount: 2,
		},
		{
			name:    "missing directory",
			missing: true,
			want:    statusUnsupported,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "firmware")
			if !tt.missing {
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
				for name, size := range tt.files {
					if err := os.WriteFile(filepath.Join(dir, name), bytes.Repeat([]byte{0}, size), 0o644); err != nil {
						t.Fatal(err)
					}
				}
			}
			r := inspectFirmware(dir, fw)
			if r.Status != tt.want {
				t.Errorf("status = %q, want %q (%s)", r.Status, tt.want, r.Error)
			}
			if len(r.Members) != 3 {
				t.Errorf("members = %d, want 3", len(r.Members))
			}
			if len(r.PartFiles) != tt.partCount {
				t.Errorf("part files = %v, want %d", r.PartFiles, tt.partCount)
			}
			if tt.partCount > 0 && r.Warning == "" {
				t.Error("partial downloads present but no warning")
			}
			if !tt.missing && r.Status == statusSupported {
				for _, m := range r.Members {
					if !m.Present || !m.SizeMatches {
						t.Errorf("member %s not complete: present=%v size=%d expected=%d", m.Name, m.Present, m.Size, m.Expected)
					}
				}
			}
		})
	}
}

func TestInspectRoot(t *testing.T) {
	tests := []struct {
		name       string
		markers    bool
		disk       bool
		diskMagic  bool
		missing    bool
		wantStatus string
		wantNXSB   bool
	}{
		{"prepared root with NXSB disk", true, true, true, false, statusSupported, true},
		{"markers but no disk", true, false, false, false, statusSupported, false},
		{"markers but unformatted disk", true, true, false, false, statusSupported, false},
		{"no markers", false, true, true, false, statusUnsupported, true},
		{"missing root", false, false, false, true, statusUnsupported, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			data := t.TempDir()
			root := filepath.Join(data, "root")
			if !tt.missing {
				if err := os.MkdirAll(root, 0o755); err != nil {
					t.Fatal(err)
				}
				if tt.markers {
					for _, name := range []string{".system-volume", "private/var/.data-volume"} {
						p := filepath.Join(root, name)
						if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
							t.Fatal(err)
						}
						if err := os.WriteFile(p, nil, 0o644); err != nil {
							t.Fatal(err)
						}
					}
				}
				if tt.disk {
					disk := filepath.Join(data, "disks", "disk0s1")
					if err := os.MkdirAll(filepath.Dir(disk), 0o755); err != nil {
						t.Fatal(err)
					}
					b := make([]byte, apfsNXSBOffset+4)
					if tt.diskMagic {
						copy(b[apfsNXSBOffset:], "NXSB")
					}
					if err := os.WriteFile(disk, b, 0o644); err != nil {
						t.Fatal(err)
					}
				}
			}
			r := inspectRoot(root)
			if r.Status != tt.wantStatus {
				t.Errorf("status = %q, want %q (%s)", r.Status, tt.wantStatus, r.Error)
			}
			if r.Disk.Present != tt.disk {
				t.Errorf("disk present = %v, want %v", r.Disk.Present, tt.disk)
			}
			if r.Disk.IsNXSB != tt.wantNXSB {
				t.Errorf("is_nxsb = %v, want %v", r.Disk.IsNXSB, tt.wantNXSB)
			}
			if tt.diskMagic && r.Disk.Magic != "4e 58 53 42" {
				t.Errorf("magic = %q, want %q", r.Disk.Magic, "4e 58 53 42")
			}
			if len(r.Markers) != 2 {
				t.Errorf("markers = %d, want 2 even when the root is missing", len(r.Markers))
			}
			if r.Disk.Path == "" {
				t.Error("disk path is empty; it is derivable without the root existing")
			}
		})
	}
}

// goodReport is a report where every check passes and the optional inputs were supplied
// and are healthy. Individual tests break one thing at a time.
func goodReport() report {
	return report{
		Host:     hostReport{OS: runtime.GOOS, Arch: runtime.GOARCH},
		LZFSE:    lzfseReport{Status: statusSupported, RoundTrip: true},
		Symlink:  symlinkReport{Status: statusSupported},
		Sparse:   sparseReport{Status: statusSupported, AllocatedKnown: true},
		Hardlink: hardlinkReport{Status: statusSupported},
		FreeSpace: freeSpaceReport{
			Status: statusSupported, Path: "/data",
			FreeBytes: 100 << 30, TotalBytes: 200 << 30,
		},
		IKernel: &ikernelReport{Status: statusSupported, HostCanExecute: true, Reason: "a Linux arm64 ELF runs natively"},
		Firmware: &firmwareReport{
			Status: statusSupported,
			Dir:    "/firmware",
			Members: []firmwareMemberReport{
				{Name: "sys.aea", Expected: 10 << 30, Present: true, SizeMatches: true},
				{Name: "cry.aea", Expected: 2 << 30, Present: true, SizeMatches: true},
				{Name: "dt.im4p", Expected: 50 << 10, Present: true, SizeMatches: true},
			},
		},
		Root: &rootReport{
			Status: statusSupported,
			Disk:   rootDiskReport{Present: true, IsNXSB: true},
		},
	}
}

func commandStatus(t *testing.T, r report, name string) string {
	t.Helper()
	for _, c := range r.Commands {
		if c.Name == name {
			if len(c.Reasons) == 0 {
				t.Errorf("command %s has no reasons", name)
			}
			return c.Status
		}
	}
	t.Fatalf("command %s missing from the summary", name)
	return ""
}

func TestSummarize(t *testing.T) {
	tests := []struct {
		name string
		make func() report
		want map[string]string
	}{
		{
			name: "all checks pass",
			make: goodReport,
			want: map[string]string{
				"install": statusSupported, "cache": statusSupported, "registry": statusSupported,
				"data": statusSupported, "job": statusSupported, "ls": statusSupported, "extract": statusSupported,
			},
		},
		{
			name: "optional inputs not checked",
			make: func() report {
				r := goodReport()
				r.IKernel, r.Firmware, r.Root = nil, nil, nil
				return r
			},
			want: map[string]string{
				"install": statusUnknown, "cache": statusSupported, "registry": statusSupported,
				"data": statusUnknown, "job": statusSupported, "ls": statusSupported, "extract": statusSupported,
			},
		},
		{
			name: "windows without symlink privilege or sparse support",
			make: func() report {
				r := goodReport()
				r.Symlink = symlinkReport{Status: statusUnsupported, Error: "A required privilege is not held by the client."}
				r.Sparse = sparseReport{Status: statusUnsupported, Detail: "the file system allocated the whole file"}
				r.IKernel = &ikernelReport{Status: statusUnsupported, HostCanExecute: false, Reason: "Windows cannot execute Linux ELF binaries natively"}
				r.Firmware, r.Root = nil, nil
				return r
			},
			want: map[string]string{
				"install": statusUnsupported, "cache": statusSupported, "registry": statusSupported,
				"data": statusUnsupported, "job": statusSupported, "ls": statusSupported, "extract": statusUnsupported,
			},
		},
		{
			name: "LZFSE broken",
			make: func() report {
				r := goodReport()
				r.LZFSE = lzfseReport{Status: statusUnsupported, Error: "round-trip mismatch"}
				return r
			},
			want: map[string]string{
				"install": statusUnsupported, "cache": statusSupported, "registry": statusUnsupported,
				"data": statusSupported, "job": statusSupported, "ls": statusUnknown, "extract": statusUnknown,
			},
		},
		{
			name: "data on a formatted disk needs no ikernel",
			make: func() report {
				r := goodReport()
				r.IKernel = nil
				return r
			},
			want: map[string]string{
				"install": statusUnknown, "cache": statusSupported, "registry": statusSupported,
				"data": statusSupported, "job": statusSupported, "ls": statusSupported, "extract": statusSupported,
			},
		},
		{
			name: "not enough free space",
			make: func() report {
				r := goodReport()
				r.FreeSpace.FreeBytes = 1 << 30
				return r
			},
			want: map[string]string{
				"install": statusUnsupported, "cache": statusSupported, "registry": statusSupported,
				"data": statusSupported, "job": statusSupported, "ls": statusSupported, "extract": statusSupported,
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := tt.make()
			r.Commands = summarize(r)
			if len(r.Commands) != 7 {
				t.Fatalf("commands = %d, want 7", len(r.Commands))
			}
			for name, want := range tt.want {
				if got := commandStatus(t, r, name); got != want {
					t.Errorf("%s = %q, want %q", name, got, want)
				}
			}
		})
	}
}

func TestHumanBytes(t *testing.T) {
	tests := []struct {
		n    uint64
		want string
	}{
		{0, "0 bytes"},
		{512, "512 bytes"},
		{1024, "1.00 KiB (1024 bytes)"},
		{1 << 30, "1.00 GiB (1073741824 bytes)"},
	}
	for _, tt := range tests {
		if got := humanBytes(tt.n); got != tt.want {
			t.Errorf("humanBytes(%d) = %q, want %q", tt.n, got, tt.want)
		}
	}
}

func TestCgoStatus(t *testing.T) {
	if got := cgoStatus(); got != "enabled" {
		t.Errorf("cgoStatus() = %q, want enabled (fwprep only builds with cgo for LZFSE)", got)
	}
}

func TestPathHelpers(t *testing.T) {
	base := t.TempDir()
	child := filepath.Join(base, "a", "b")
	if !pathWithin(child, base) {
		t.Errorf("pathWithin(%q, %q) = false", child, base)
	}
	if pathWithin(base, child) {
		t.Errorf("pathWithin(%q, %q) = true", base, child)
	}
	if !pathWithin(base, base) {
		t.Error("a directory is not within itself")
	}
	if got := nearestExistingDir(child); got != base {
		t.Errorf("nearestExistingDir(%q) = %q, want %q", child, got, base)
	}
	if got := doctorDataPath(doctorOptions{data: child}); got != child {
		t.Errorf("doctorDataPath(-data) = %q, want %q", got, child)
	}
	if got := doctorDataPath(doctorOptions{root: filepath.Join(base, "root")}); got != base {
		t.Errorf("doctorDataPath(-root) = %q, want %q", got, base)
	}

	firmware := filepath.Join(base, "firmware")
	root := filepath.Join(base, "root")
	for _, dir := range []string{firmware, root} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	candidates := probeBaseCandidates(doctorOptions{firmware: firmware, root: root}, firmware)
	if len(candidates) == 0 {
		t.Fatal("no probe base candidates")
	}
	for _, c := range candidates {
		if pathWithin(c, firmware) || pathWithin(c, root) {
			t.Errorf("probe base candidate %q is inside the firmware or root", c)
		}
	}
	if got := pickProbeBase(candidates); got == "" {
		t.Error("pickProbeBase rejected every writable candidate")
	}
}

// snapshotTree records every entry and file body under dir, so a test can prove the
// doctor did not change it.
func snapshotTree(t *testing.T, dir string) map[string]string {
	t.Helper()
	out := map[string]string{}
	err := filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if info.IsDir() {
			out[rel] = "dir"
			return nil
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		out[rel] = string(b)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// TestDoctorRunAndReadOnly runs the real command with synthetic inputs and checks both
// output modes and that the firmware and root are byte-for-byte untouched afterwards.
func TestDoctorRunAndReadOnly(t *testing.T) {
	data := t.TempDir()
	firmware := filepath.Join(data, "firmware")
	root := filepath.Join(data, "root")
	probeData := filepath.Join(data, "data")
	for _, dir := range []string{firmware, root, probeData} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(firmware, "sys.aea"), []byte("synthetic"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(firmware, "sys.aea.part"), []byte("part"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".system-volume", "private/var/.data-volume"} {
		p := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	disk := filepath.Join(data, "disks", "disk0s1")
	if err := os.MkdirAll(filepath.Dir(disk), 0o755); err != nil {
		t.Fatal(err)
	}
	diskBytes := make([]byte, apfsNXSBOffset+4)
	copy(diskBytes[apfsNXSBOffset:], "NXSB")
	if err := os.WriteFile(disk, diskBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	ikernel := filepath.Join(data, "ikernel")
	if err := os.WriteFile(ikernel, syntheticELF(0xb7, true), 0o755); err != nil {
		t.Fatal(err)
	}
	beforeFirmware := snapshotTree(t, firmware)
	beforeRoot := snapshotTree(t, root)

	args := []string{"-json", "-firmware", firmware, "-root", root, "-ikernel", ikernel, "-data", probeData}
	var stdout, stderr bytes.Buffer
	if err := runDoctor(args, &stdout, &stderr); err != nil {
		t.Fatalf("runDoctor: %v (stderr: %s)", err, stderr.String())
	}
	if stderr.Len() != 0 {
		t.Errorf("stderr = %q, want empty", stderr.String())
	}
	var raw map[string]any
	if err := json.Unmarshal(stdout.Bytes(), &raw); err != nil {
		t.Fatalf("output is not valid JSON: %v\n%s", err, stdout.String())
	}
	for _, key := range []string{"host", "lzfse", "symlink", "sparse", "hardlink", "free_space", "ikernel", "firmware", "root", "commands"} {
		if _, ok := raw[key]; !ok {
			t.Errorf("JSON output has no %q", key)
		}
	}
	commands, ok := raw["commands"].([]any)
	if !ok || len(commands) != 7 {
		t.Fatalf("commands = %v, want 7 entries", raw["commands"])
	}
	if !strings.Contains(stdout.String(), `"symlink"`) || !strings.Contains(stdout.String(), `"status"`) {
		t.Error("JSON output is missing expected fields")
	}

	// The human report must run and mention the same sections.
	var text bytes.Buffer
	if err := runDoctor([]string{"-firmware", firmware, "-root", root, "-ikernel", ikernel, "-data", probeData}, &text, &stderr); err != nil {
		t.Fatalf("runDoctor text: %v", err)
	}
	for _, want := range []string{"host", "lzfse", "symlink", "sparse files", "hardlink", "free space", "ikernel", "firmware", "root", "subcommands that can run natively here"} {
		if !strings.Contains(text.String(), want) {
			t.Errorf("human output does not mention %q", want)
		}
	}

	if after := snapshotTree(t, firmware); !reflect.DeepEqual(beforeFirmware, after) {
		t.Error("the firmware directory changed")
	}
	if after := snapshotTree(t, root); !reflect.DeepEqual(beforeRoot, after) {
		t.Error("the root directory changed")
	}
}

func TestDoctorFlagErrors(t *testing.T) {
	var out, errOut bytes.Buffer
	if err := runDoctor([]string{"-no-such-flag"}, &out, &errOut); err == nil {
		t.Error("an unknown flag was accepted")
	}
	out.Reset()
	errOut.Reset()
	if err := runDoctor([]string{"unexpected"}, &out, &errOut); err == nil {
		t.Error("an unexpected positional argument was accepted")
	}
}

func TestReportJSONShapes(t *testing.T) {
	r := goodReport()
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	var back report
	if err := json.Unmarshal(b, &back); err != nil {
		t.Fatal(err)
	}
	if back.Sparse.AllocatedSize != nil {
		t.Error("unset allocated size did not round-trip as null")
	}
	if back.Host.OS == "" {
		t.Error("host os did not round-trip")
	}
}

func Example_report() {
	// The JSON keys are part of the command's interface; keep a short, checked example
	// of the shape consumers can rely on.
	r := report{Host: hostReport{OS: runtime.GOOS, Arch: runtime.GOARCH, CGOEnabled: cgoStatus()}}
	b, _ := json.Marshal(r)
	fmt.Println(strings.HasPrefix(string(b), `{"host":{`))
	// Output: true
}
