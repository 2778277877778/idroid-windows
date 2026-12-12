#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs inside the Debian arm64 rootfs as PID 1. The iOS root is the firmware install's.
set -e
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
PANEL_PORT="${IDROID_PANEL_PORT:-27042}"
REFRESH="${IDROID_REFRESH:-60}"
mkdir -p /dev /proc /sys
if [ ! -f /data/root/.system-volume ] || [ ! -f /data/root/private/var/.data-volume ]; then
    echo "idroid-run: /data/root is not prepared (fwprep install did not finish)"
    exec /bin/sh
fi
if [ -x /usr/local/bin/fwprep ]; then
    /usr/local/bin/fwprep job -root /data/root || true
fi
echo "idroid-run: exec ikernel (panel port $PANEL_PORT, refresh $REFRESH)"
exec /usr/local/bin/ikernel --root /data/root --panel-port "$PANEL_PORT" --refresh "$REFRESH" /sbin/launchd
