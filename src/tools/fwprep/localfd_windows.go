// SPDX-License-Identifier: GPL-3.0-or-later

//go:build windows

package main

import (
	"fmt"
	"os"
)

// receiveFirmwareFD receives a seekable firmware descriptor over a private Unix socket,
// which is how the Android app hands fwprep an IPSW it already has open. Windows has no
// SCM_RIGHTS descriptor passing; a Windows caller passes the IPSW path (or redirects it on
// stdin with -local-ipsw), so this transport is explicitly unavailable rather than faked.
func receiveFirmwareFD(path string) (*os.File, error) {
	return nil, fmt.Errorf("receiving a firmware descriptor over a Unix socket is not supported on Windows; pass the IPSW path instead of -local-ipsw-socket")
}
