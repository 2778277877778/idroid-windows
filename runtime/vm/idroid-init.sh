#!/bin/busybox sh
# SPDX-License-Identifier: GPL-3.0-or-later
# iDroid Windows runtime init: load the virtio/ext4 stack from the initramfs, mount the
# ext4 iDroid root, then start ikernel as PID 1 of the Debian arm64 userland.
/bin/busybox --install -s /bin 2>/dev/null
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
for m in failover net_failover virtio_net virtio_mmio virtio_blk crc16 mbcache jbd2 ext4; do
    [ -f "/modules/$m.ko" ] && insmod "/modules/$m.ko" 2>/dev/null
done
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
ip route add default via 10.0.2.2 2>/dev/null
mkdir -p /root
mount -t ext4 -o rw /dev/vda /root || { echo "idroid-init: root mount failed"; exec /bin/sh; }
mount --bind /dev /root/dev 2>/dev/null
mount -t proc proc /root/proc 2>/dev/null
mount -t sysfs sysfs /root/sys 2>/dev/null
cp /guest_shell.py /root/tmp/guest_shell.py 2>/dev/null; chmod +x /root/tmp/guest_shell.py 2>/dev/null; chroot /root /usr/bin/python3 /tmp/guest_shell.py >/dev/null 2>&1 & echo "idroid-init: root mounted; starting ikernel"
exec chroot /root /bin/sh -c 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH; export IDROID_PANEL_BIND=0.0.0.0; exec /usr/local/bin/ikernel -e CA_DISABLE_ASYNCHRONOUS=1 --root /data/root --panel-port 27042 --refresh 60 /sbin/launchd'


