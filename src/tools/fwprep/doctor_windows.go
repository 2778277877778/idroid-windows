// SPDX-License-Identifier: GPL-3.0-or-later

//go:build windows

package main

import (
	"os"
	"unsafe"

	"golang.org/x/sys/windows"
)

// dataVolumeFree reports the space available to the caller and the volume's total size
// for the volume holding path. It is the Windows half of the doctor's free-space check;
// the Unix half (statfs) is in doctor_unix.go.
func dataVolumeFree(path string) (free, total uint64, err error) {
	dir, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, 0, err
	}
	var freeToCaller, totalBytes, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(dir, &freeToCaller, &totalBytes, &totalFree); err != nil {
		return 0, 0, err
	}
	return freeToCaller, totalBytes, nil
}

// setSparse asks NTFS (or whichever file system backs f) to store the file with holes,
// with FSCTL_SET_SPARSE. Without this a truncated file is not sparse on Windows; the
// attribute is set before the file is extended, so extending it allocates nothing.
func setSparse(f *os.File) error {
	var returned uint32
	return windows.DeviceIoControl(windows.Handle(f.Fd()), windows.FSCTL_SET_SPARSE,
		nil, 0, nil, 0, &returned, nil)
}

// fileStandardInfo is FILE_STANDARD_INFO (winbase.h): the allocation size and end-of-file
// size GetFileInformationByHandleEx returns for FileStandardInfo. x/sys/windows does not
// declare the struct, only the information class.
type fileStandardInfo struct {
	AllocationSize int64
	EndOfFile      int64
	NumberOfLinks  uint32
	DeletePending  byte
	Directory      byte
}

// allocatedSize reports how many bytes the file system has actually allocated to path,
// from FILE_STANDARD_INFO.AllocationSize. The second result is false when it cannot be
// read. This is what distinguishes a sparse file from one that really occupies the disk.
func allocatedSize(path string) (uint64, bool) {
	f, err := os.Open(path)
	if err != nil {
		return 0, false
	}
	defer f.Close()
	var info fileStandardInfo
	err = windows.GetFileInformationByHandleEx(windows.Handle(f.Fd()), windows.FileStandardInfo,
		(*byte)(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info)))
	if err != nil {
		return 0, false
	}
	return uint64(info.AllocationSize), true
}
