// SPDX-License-Identifier: GPL-3.0-or-later

//go:build !windows

package main

import (
	"os"
	"syscall"
)

// dataVolumeFree reports the space available to the caller and the volume's total size
// for the file system holding path. It is the Unix half of the doctor's free-space check;
// the Windows half (GetDiskFreeSpaceExW) is in doctor_windows.go.
func dataVolumeFree(path string) (free, total uint64, err error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return 0, 0, err
	}
	block := uint64(st.Bsize)
	return uint64(st.Bavail) * block, uint64(st.Blocks) * block, nil
}

// setSparse marks f for sparse allocation. Unix file systems have no per-file flag:
// truncate(2) beyond the end already leaves holes, so there is nothing to set and a
// file system that cannot store holes simply allocates the blocks (the allocation check
// reports that).
func setSparse(f *os.File) error { return nil }

// allocatedSize reports how many bytes the file system has actually allocated to path,
// from the POSIX st_blocks count (in 512-byte units). The second result is false when the
// platform does not expose that count or the file cannot be stat'ed.
func allocatedSize(path string) (uint64, bool) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, false
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st.Blocks < 0 {
		return 0, false
	}
	return uint64(st.Blocks) * 512, true
}
