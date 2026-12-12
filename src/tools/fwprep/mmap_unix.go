// SPDX-License-Identifier: GPL-3.0-or-later

//go:build !windows

package main

import (
	"os"
	"syscall"
)

// mapFile gives fn the file, mapped shared and writable: what fn changes is the file's.
// The Windows implementation is in mmap_windows.go; both keep the same contract.
func mapFile(path string, fn func(b []byte) error) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.Size() < 0x200 {
		return err
	}
	b, err := syscall.Mmap(int(f.Fd()), 0, int(info.Size()), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		return err
	}
	defer syscall.Munmap(b)
	return fn(b)
}
