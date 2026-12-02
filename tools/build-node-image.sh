#!/bin/bash
# build-node-image.sh - build a volatile (RAM-only) Ubuntu 22.04 OS image for
# the VCA2 Xeon E3 nodes, bootable with:  vcactl boot <card> <cpu> <image>
#
# Run on the HOST (sugarbelle) as root, after 'tools/vca-bringup.sh build':
#   sudo tools/build-node-image.sh [options]
#
# Options:
#   --out DIR            output directory (default: ./build/node-image)
#   --kver VERSION       node kernel (default: running kernel; must match the
#                        built modules in ./modules, which are reused as-is)
#   --ssh-key FILE       public key for root@node (default: invoking user's
#                        ~/.ssh/id_*.pub, if any)
#   --root-password PW   set a root password (default: locked; key/console only)
#   --rootfs DIR         skip debootstrap and use an existing rootfs dir (testing)
#   --keep               keep the work directory
#
# Image layout (same as upstream VCAC-SW "volatile-bm"): a bare FAT filesystem
# holding EFI/BOOT/BOOTX64.EFI (standalone GRUB), grub.cfg, startup.nsh,
# vmlinuz-<kver> and vca_initramfs.img. The initramfs IS the whole root
# filesystem (upstream's NOLOOP variant): the node runs entirely from RAM and
# nothing persists across reboots.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/node-image"
KVER="$(uname -r)"
SSH_KEY=""
ROOT_PW=""
ROOTFS_IN=""
KEEP=0
SUITE=jammy
MIRROR=http://archive.ubuntu.com/ubuntu

while [ $# -gt 0 ]; do
	case "$1" in
	--out) OUT="$2"; shift 2;;
	--kver) KVER="$2"; shift 2;;
	--ssh-key) SSH_KEY="$2"; shift 2;;
	--root-password) ROOT_PW="$2"; shift 2;;
	--rootfs) ROOTFS_IN="$2"; shift 2;;
	--keep) KEEP=1; shift;;
	-h|--help) sed -n '2,24p' "$0"; exit 0;;
	*) echo "unknown option $1" >&2; exit 2;;
	esac
done

say() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"

IMG_NAME="vca_node_ubuntu22.04_k${KVER}.img"
WORK="$(mktemp -d /var/tmp/vca-node-image.XXXX)"
RFS="$WORK/rootfs"
cleanup() {
	for m in dev/pts dev proc sys; do mountpoint -q "$RFS/$m" 2>/dev/null && umount -l "$RFS/$m"; done
	[ "$KEEP" -eq 1 ] && echo "work dir kept: $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT

# --- host tools --------------------------------------------------------------
say "checking host tools"
need_pkgs=()
command -v debootstrap >/dev/null || need_pkgs+=(debootstrap)
command -v mkfs.vfat >/dev/null || need_pkgs+=(dosfstools)
command -v mcopy >/dev/null || need_pkgs+=(mtools)
command -v cpio >/dev/null || need_pkgs+=(cpio)
command -v zstd >/dev/null || need_pkgs+=(zstd)
command -v grub-mkstandalone >/dev/null || need_pkgs+=(grub-common)
[ -d /usr/lib/grub/x86_64-efi ] || need_pkgs+=(grub-efi-amd64-bin)
if [ ${#need_pkgs[@]} -gt 0 ]; then
	say "installing: ${need_pkgs[*]} (build tools only; the host bootloader is not touched)"
	apt-get install -y --no-install-recommends "${need_pkgs[@]}"
fi

MODS=$(find "$ROOT/modules" -name '*.ko' | wc -l)
[ "$MODS" -eq 18 ] || die "expected 18 built modules in $ROOT/modules (found $MODS); run 'tools/vca-bringup.sh build' first"
MOD_VERMAGIC=$(modinfo -F vermagic "$ROOT/modules/plx87xx.ko" | awk '{print $1}')
[ "$MOD_VERMAGIC" = "$KVER" ] || die "modules were built for $MOD_VERMAGIC but node kernel is $KVER"

# --- rootfs ------------------------------------------------------------------
PKGS=systemd,systemd-sysv,udev,dbus,kmod,pciutils,iproute2,iputils-ping,net-tools,\
openssh-server,isc-dhcp-client,ifupdown,dmidecode,lm-sensors,procps,less,nano,\
gawk,ca-certificates,nfs-common,rpcbind,netbase,bash-completion,util-linux

if [ -n "$ROOTFS_IN" ]; then
	say "using existing rootfs $ROOTFS_IN"
	cp -a "$ROOTFS_IN" "$RFS"
else
	say "debootstrap $SUITE (minbase) -> $RFS"
	debootstrap --variant=minbase --components=main,universe --include="$PKGS" \
		"$SUITE" "$RFS" "$MIRROR"

	cat > "$RFS/etc/apt/sources.list" <<-EOF
	deb $MIRROR $SUITE main universe
	deb $MIRROR $SUITE-updates main universe
	deb http://security.ubuntu.com/ubuntu $SUITE-security main universe
	EOF

	mount --bind /dev "$RFS/dev"; mount --bind /dev/pts "$RFS/dev/pts"
	mount -t proc proc "$RFS/proc"; mount -t sysfs sys "$RFS/sys"

	say "installing node kernel linux-image-$KVER"
	# No initramfs is generated inside the rootfs: the rootfs itself becomes it.
	mkdir -p "$RFS/etc/initramfs-tools"
	chroot "$RFS" /bin/bash -euc "
		export DEBIAN_FRONTEND=noninteractive
		apt-get update
		apt-get install -y --no-install-recommends linux-image-$KVER linux-modules-$KVER
		apt-get clean
	"
	for m in dev/pts dev proc sys; do umount -l "$RFS/$m"; done
fi
[ -f "$RFS/boot/vmlinuz-$KVER" ] || die "kernel $KVER not present in rootfs"

# --- VCA modules + node-side configuration -----------------------------------
say "installing VCA modules (node side)"
EXTRA="$RFS/lib/modules/$KVER/extra/vca"
mkdir -p "$EXTRA"
(cd "$ROOT/modules" && find . -name '*.ko' -exec cp --parents {} "$EXTRA/" \;)
depmod -b "$RFS" "$KVER"

say "configuring node OS"
S="$ROOT/modules/scripts"
mkdir -p "$RFS/usr/sbin"
install -m 755 "$S/vca_agent.sh"   "$RFS/usr/sbin/vca_agent.sh"
install -m 755 "$S/vca_eth_cfg.sh" "$RFS/usr/sbin/vca_eth_cfg.sh"
ln -sf /usr/sbin/vca_eth_cfg.sh "$RFS/sbin/vca_eth_cfg.sh" 2>/dev/null || true
mkdir -p "$RFS/etc/systemd/system/multi-user.target.wants" "$RFS/etc/systemd/system/getty.target.wants" \
	"$RFS/etc/modprobe.d" "$RFS/etc/udev/rules.d" "$RFS/etc/modules-load.d" "$RFS/usr/sbin" "$RFS/sbin"
install -m 644 "$S/vca_agent.service" "$RFS/etc/systemd/system/vca_agent.service"
ln -sf /etc/systemd/system/vca_agent.service "$RFS/etc/systemd/system/multi-user.target.wants/vca_agent.service"

# Card-side variant of upstream vca_setup.sh / archive_scripts/vca/postadd.sh
cat > "$RFS/etc/vca_config" <<-'EOF'
#!/bin/bash
export VCA_DRIVER_NAME='plx87xx'
export VCA_ETH_RULE='/etc/udev/rules.d/97-eth_up.rules'
export VCA_MODPROBE_DEP_FILE='/etc/modprobe.d/vca.conf'
export VCA_ETH_SCRIPT='/sbin/vca_eth_cfg.sh'
EOF
echo 'softdep plx87xx pre: vca_virtio vop vca_csa plx87xx_dma' > "$RFS/etc/modprobe.d/vca.conf"
echo 'blacklist e1000e' > "$RFS/etc/modprobe.d/blacklist-e1000e.conf"
echo 'SUBSYSTEM=="net", ACTION=="add", KERNEL=="eth*", RUN+="/sbin/vca_eth_cfg.sh $name"' \
	> "$RFS/etc/udev/rules.d/97-eth_up.rules"
# Make sure the VCA stack loads even if PCI autoload ordering differs.
printf 'vca_csa\nvop\nplx87xx_dma\nplx87xx\n' > "$RFS/etc/modules-load.d/vca.conf"

echo vca-node > "$RFS/etc/hostname"      # replaced at runtime by vcactl's net_config
printf '127.0.0.1 localhost\n::1 localhost\n' > "$RFS/etc/hosts"
: > "$RFS/etc/fstab"
ln -sf /proc/self/mounts "$RFS/etc/mtab"
# Network is configured by the host via /sys/class/vca/vca/net_config; keep
# anything else from fighting over eth0, and don't wait for it at boot.
rm -f "$RFS"/etc/netplan/*.yaml 2>/dev/null || true
for u in systemd-networkd-wait-online.service apt-daily.timer apt-daily-upgrade.timer \
	 e2scrub_all.timer fstrim.timer motd-news.timer; do
	ln -sf /dev/null "$RFS/etc/systemd/system/$u"
done
# Serial console on ttyS0 (what the VCA node BIOS exposes)
ln -sf /lib/systemd/system/serial-getty@.service \
	"$RFS/etc/systemd/system/getty.target.wants/serial-getty@ttyS0.service" 2>/dev/null || true
sed -i 's/#Storage=auto/Storage=volatile/' "$RFS/etc/systemd/journald.conf" 2>/dev/null || true

# Access: SSH key for root, password only if explicitly given
if [ -z "$SSH_KEY" ] && [ -n "${SUDO_USER:-}" ]; then
	SSH_KEY=$(ls "$(getent passwd "$SUDO_USER" | cut -d: -f6)"/.ssh/id_*.pub 2>/dev/null | head -1 || true)
fi
if [ -n "$SSH_KEY" ]; then
	install -d -m 700 "$RFS/root/.ssh"
	install -m 600 "$SSH_KEY" "$RFS/root/.ssh/authorized_keys"
	say "root SSH key: $SSH_KEY"
fi
if [ -n "$ROOT_PW" ]; then
	echo "root:$ROOT_PW" | chroot "$RFS" chpasswd
	sed -i -E 's/^#?\s*PermitRootLogin.*/PermitRootLogin yes/' "$RFS/etc/ssh/sshd_config" 2>/dev/null || true
else
	sed -i -E 's/^#?\s*PermitRootLogin.*/PermitRootLogin prohibit-password/' "$RFS/etc/ssh/sshd_config" 2>/dev/null || true
	[ -n "$SSH_KEY" ] || echo "WARNING: no SSH key and no root password: node is reachable only via 'vcactl' and serial console" >&2
fi
# Unique host keys per boot are generated on first start
rm -f "$RFS"/etc/ssh/ssh_host_*
mkdir -p "$RFS/etc/systemd/system/ssh.service.d"
printf '[Service]\nExecStartPre=/usr/bin/ssh-keygen -A\n' > "$RFS/etc/systemd/system/ssh.service.d/hostkeys.conf"
: > "$RFS/etc/machine-id"

# Trim what a RAM-only node never needs
rm -rf "$RFS"/usr/share/doc/* "$RFS"/usr/share/man/* "$RFS"/usr/share/info/* \
	"$RFS"/var/cache/apt/* "$RFS"/var/lib/apt/lists/* "$RFS"/var/log/*.log
find "$RFS/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'en*' -exec rm -rf {} + 2>/dev/null || true

# --- initramfs = rootfs ------------------------------------------------------
say "packing rootfs into initramfs (zstd)"
cp "$RFS/boot/vmlinuz-$KVER" "$WORK/vmlinuz-$KVER"
rm -f "$RFS"/boot/vmlinuz* "$RFS"/boot/initrd* "$RFS"/boot/System.map* "$RFS"/vmlinuz* "$RFS"/initrd.img*
ln -sf /lib/systemd/systemd "$RFS/init"
(cd "$RFS" && find . -xdev -print0 | cpio --null --create --format=newc --quiet) \
	| zstd -19 -T0 -q > "$WORK/vca_initramfs.img"
say "rootfs $(du -sh --apparent-size "$RFS" | cut -f1) -> initramfs $(du -h "$WORK/vca_initramfs.img" | cut -f1)"

# --- boot loader + FAT image -------------------------------------------------
say "building standalone GRUB EFI"
printf 'set root=(hd0)\nconfigfile (hd0)/grub.cfg\n' > "$WORK/memdisk-grub.cfg"
grub-mkstandalone -d /usr/lib/grub/x86_64-efi -O x86_64-efi --fonts=unicode \
	--locales= --themes= -o "$WORK/BOOTX64.EFI" "boot/grub/grub.cfg=$WORK/memdisk-grub.cfg"

# Upstream grub_baremetal.cfg, adapted: no root= (the initramfs is root),
# classic eth0 naming (net_config and vca_agent expect eth0).
cat > "$WORK/grub.cfg" <<EOF
insmod all_video
terminal_input console
terminal_output console
set timeout=0
set default=0
menuentry "VCA node Ubuntu 22.04 $KVER" {
	linux /vmlinuz-$KVER console=ttyS0,115200n8 net.ifnames=0 biosdevname=0 rdinit=/init
	initrd /vca_initramfs.img
}
EOF
echo 'fs0:\EFI\BOOT\BOOTX64.EFI' > "$WORK/startup.nsh"

payload_mb=$(( ( $(stat -c %s "$WORK/vca_initramfs.img") + $(stat -c %s "$WORK/vmlinuz-$KVER") + $(stat -c %s "$WORK/BOOTX64.EFI") ) / 1048576 ))
fat_mb=$(( payload_mb + 50 )); [ "$fat_mb" -lt 100 ] && fat_mb=100
mkdir -p "$OUT"
IMG="$OUT/$IMG_NAME"
rm -f "$IMG"
truncate -s "${fat_mb}M" "$IMG"
mkfs.vfat -F 32 -n VCABOOT "$IMG" >/dev/null
export MTOOLS_SKIP_CHECK=1
mmd -i "$IMG" ::/EFI ::/EFI/BOOT
mcopy -i "$IMG" "$WORK/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$IMG" "$WORK/grub.cfg" "$WORK/startup.nsh" "$WORK/vmlinuz-$KVER" "$WORK/vca_initramfs.img" ::/
mdir -i "$IMG" ::/ ; mdir -i "$IMG" ::/EFI/BOOT

chmod 644 "$IMG"
say "done: $IMG (${fat_mb} MB)"
echo "Boot a node:  vcactl boot 0 0 $IMG && vcactl wait 0 0"
