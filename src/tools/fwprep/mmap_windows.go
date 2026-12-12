// SPDX-License-Identifier: GPL-3.0-or-later

//go:build windows

package main

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

// mapFile gives fn the file, mapped shared and writable: what fn changes is the file's.
// Windows has no mmap(2); a page-file-backed section (CreateFileMapping/MapViewOfFile)
// gives the same shared, writable view of the file, so the cache patching code is shared
// unchanged between Unix and Windows. The view is not Go-managed memory, so the uintptr
// handed back by MapViewOfFile is a stable address for the mapping's lifetime.
//
//go:nocheckptr
func mapFile(path string, fn func(b []byte) error) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	size := info.Size()
	if size < 0x200 {
		return fmt.Errorf("%s: file is too small to map (%d bytes)", path, size)
	}
	if uint64(size) > uint64(^uintptr(0)>>1) {
		return fmt.Errorf("%s: file is too large to map on this platform", path)
	}
	h, err := syscall.CreateFileMapping(syscall.Handle(f.Fd()), nil, syscall.PAGE_READWRITE,
		uint32(uint64(size)>>32), uint32(size), nil)
	if err != nil {
		return fmt.Errorf("%s: CreateFileMapping: %w", path, err)
	}
	defer syscall.CloseHandle(h)
	addr, err := syscall.MapViewOfFile(h, syscall.FILE_MAP_WRITE, 0, 0, uintptr(size))
	if err != nil {
		return fmt.Errorf("%s: MapViewOfFile: %w", path, err)
	}
	defer syscall.UnmapViewOfFile(addr)
	b := unsafe.Slice((*byte)(unsafe.Pointer(addr)), int(size))
	return fn(b)
}
