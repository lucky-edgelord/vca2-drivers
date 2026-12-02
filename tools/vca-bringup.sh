#!/bin/bash
# vca-bringup.sh - staged, reversible bring-up of the Intel VCA2 host stack
# on Ubuntu 22.04 (5.15 GA kernel).
#
#   sudo tools/vca-bringup.sh preflight     # read-only checks (no root needed)
#   sudo tools/vca-bringup.sh build         # build modules + vcactl/vcactld
#   sudo tools/vca-bringup.sh install       # install; hardware autoload BLACKLISTED
#   sudo tools/vca-bringup.sh load-sw       # stage 1: software-only modules
#   sudo tools/vca-bringup.sh load-hw       # stage 2: plx87xx_dma + plx87xx (touches the card)
#   sudo tools/vca-bringup.sh status        # lsmod, /dev/vca*, vcactl status
#   sudo tools/vca-bringup.sh netcheck      # ping nodes over virtio-net (after nodes boot)
#   sudo tools/vca-bringup.sh unload        # remove all VCA modules
#   sudo tools/vca-bringup.sh enable-autoload   # only after load-hw is proven stable
#   sudo tools/vca-bringup.sh uninstall     # full rollback of 'install'
#
# Every step logs to /var/log/vca-bringup/. Nothing here enables the
# vcactl.service auto-boot unit; boot nodes by hand with vcactl.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KVER="${KVER:-$(uname -r)}"
KDIR_OVERRIDE="${KDIR:-}"
KDIR="${KDIR_OVERRIDE:-/lib/modules/$KVER/build}"
APPS_BUILD="$ROOT/build/apps"
EXTRA_DIR="/lib/modules/$KVER/extra/vca"
MODPROBE_CONF=/etc/modprobe.d/vca.conf
BLACKLIST_CONF=/etc/modprobe.d/vca-bringup-blacklist.conf
STATE_DIR=/var/lib/vca-bringup
LOG_DIR=/var/log/vca-bringup
NODE_IPS=(172.32.1.1 172.32.2.1 172.32.3.1)   # defaults from apps/vca_config.d/vca_config.xml

# Load order follows symbol dependencies (see modinfo depends).
SW_MODULES=(vop_bus vca_csm_bus vca_mgr_bus vca_mgr_extd_bus vca_csa_bus
	    vca_virtio_ring vca_virtio vca_vringh vca_virtio_net
	    vop vca_csm vca_mgr vca_mgr_extd vcablk_bckend vcablkfe)
HW_MODULES=(plx87xx_dma plx87xx)

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_off=$'\e[0m'
ok()   { echo "${c_grn}[ OK ]${c_off} $*"; }
warn() { echo "${c_yel}[WARN]${c_off} $*"; }
fail() { echo "${c_red}[FAIL]${c_off} $*"; }
die()  { fail "$*"; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "run with sudo"; }

start_log() {
	mkdir -p "$LOG_DIR"
	LOG="$LOG_DIR/$(date +%Y%m%d-%H%M%S)-$1.log"
	exec > >(tee -a "$LOG") 2>&1
	echo "# $0 $* ($(date), kernel $KVER)"
}

# --- dmesg watching -------------------------------------------------------
dmesg_mark() { DMESG_LINES=$(dmesg | wc -l); }
dmesg_new()  { dmesg | tail -n +"$((DMESG_LINES + 1))"; }
dmesg_bad() {
	# Anything here means stop and unload.
	dmesg_new | grep -E 'BUG:|Oops|general protection|Call Trace|WARNING: CPU|kernel BUG|DMAR:.*fault|IOMMU.*fault|AER:.*(Uncorrected|Fatal)|module verification failed|Lockdown'
}

# --- preflight ------------------------------------------------------------
cmd_preflight() {
	local bad=0
	echo "== kernel"
	case "$KVER" in
	5.15.*) ok "kernel $KVER (5.15 GA, the ported target)";;
	*) warn "kernel $KVER is not 5.15; build may fail (6.8 has lint errors pending)";;
	esac
	[ -d "$KDIR" ] && ok "headers at $KDIR" || { fail "missing headers: apt install linux-headers-$KVER"; bad=1; }
	gcc --version | head -1

	echo "== secure boot"
	if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
		fail "Secure Boot is ON: unsigned out-of-tree modules will be rejected."
		echo "       Disable Secure Boot in RBSU, or sign the .ko files with an enrolled MOK."
		bad=1
	else
		ok "Secure Boot off (or mokutil unavailable)"
	fi

	echo "== card on PCIe"
	local ids
	ids=$(lspci -Dnn 2>/dev/null | grep -E '\[8086:29(5[0-9a-fA-F])\]|\[10b5:87(a0|a1|b0|b1|d0|e0)\]' -i)
	if [ -n "$ids" ]; then
		ok "VCA devices found:"; echo "$ids" | sed 's/^/       /'
		local n; n=$(echo "$ids" | grep -ciE '8086:295[456]')
		[ "$n" -eq 3 ] && ok "3 node endpoints (2954/2955/2956)" || warn "expected 3 node endpoints, saw $n"
		echo "$ids" | awk '{print $1}' | while read -r bdf; do
			local sta; sta=$(lspci -s "$bdf" -vv 2>/dev/null | grep -m1 'LnkSta:' | sed 's/^\s*//')
			echo "       $bdf $sta"
		done
	else
		fail "no VCA PCI IDs visible. Check card seating, aux power, riser, and RBSU 64-bit BAR / above-4G option."
		bad=1
	fi

	echo "== IOMMU"
	if [ -d /sys/class/iommu ] && [ -n "$(ls /sys/class/iommu 2>/dev/null)" ]; then
		ok "IOMMU active (the mainline quirk_pex_vca_alias covers VCA DMA aliases)"
	else
		ok "IOMMU not active"
	fi
	grep -o 'intel_iommu=[^ ]*\|iommu=[^ ]*' /proc/cmdline || true

	echo "== already loaded?"
	lsmod | grep -E '^(plx87xx|vop|vca_)' && warn "VCA modules already loaded" || ok "none loaded"

	echo "== userspace build deps"
	for p in cmake g++ ; do command -v $p >/dev/null && ok "$p" || { fail "missing $p"; bad=1; }; done
	[ -e /usr/include/boost/version.hpp ] && ok "boost headers" || { fail "apt install libboost-thread-dev libboost-system-dev"; bad=1; }
	return $bad
}

# --- build ----------------------------------------------------------------
cmd_build() {
	start_log build
	make -C "$ROOT/modules" KERNEL_SRC="$KDIR" KERNEL_VERSION="$KVER" || die "module build failed"
	local n; n=$(find "$ROOT/modules" -name '*.ko' | wc -l)
	[ "$n" -eq 18 ] || warn "expected 18 .ko files, found $n"
	ok "$n modules built"
	cmake -S "$ROOT/apps" -B "$APPS_BUILD" -DOS=UBUNTU -DDESTDIR= -DSGX= || die "cmake failed"
	make -C "$APPS_BUILD" -j"$(nproc)" || die "apps build failed"
	ok "vcactl/vcactld built in $APPS_BUILD/bin"
}

# --- install / uninstall ---------------------------------------------------
cmd_install() {
	need_root; start_log install
	[ -n "$(find "$ROOT/modules" -name '*.ko' 2>/dev/null)" ] || die "run 'build' first"
	[ -x "$APPS_BUILD/bin/vcactl" ] || die "run 'build' first"
	mkdir -p "$STATE_DIR"

	# 1) Block hardware autoload BEFORE the modules become visible to depmod/udev.
	cat > "$BLACKLIST_CONF" <<-EOF
	# Written by vca-bringup.sh: stop udev auto-loading the PCI drivers at boot
	# until bring-up is validated. Explicit 'modprobe plx87xx' still works.
	# Remove with: vca-bringup.sh enable-autoload
	blacklist plx87xx
	blacklist plx87xx_dma
	EOF
	ok "autoload blacklisted ($BLACKLIST_CONF)"

	# 2) Modules -> /lib/modules/$KVER/extra/vca (where upstream scripts expect them)
	make -C "$KDIR" M="$ROOT/modules" INSTALL_MOD_DIR=extra/vca modules_install || die "modules_install failed"
	depmod -a "$KVER"
	find "$EXTRA_DIR" -name '*.ko*' | sort > "$STATE_DIR/modules.list"
	ok "$(wc -l < "$STATE_DIR/modules.list") modules installed in $EXTRA_DIR"

	# 3) softdep (host variant from upstream modules/scripts/vca_setup.sh)
	cat > "$MODPROBE_CONF" <<-EOF
	# VCA2 host: load the software stack before the PCI driver.
	softdep plx87xx pre: vca_virtio vca_csm vop vca_mgr vca_mgr_extd plx87xx_dma
	EOF
	ok "wrote $MODPROBE_CONF"

	# 4) Userspace (upstream CMake install rules) + group/dirs from pkg_scripts/preinst
	getent group vcausers >/dev/null || groupadd vcausers
	getent passwd vcausers_default >/dev/null || \
		adduser --system --gid "$(getent group vcausers | cut -d: -f3)" vcausers_default
	install -d -m 775 -g vcausers /var/lock/vca /var/log/vca
	make -C "$APPS_BUILD" install || die "apps install failed"
	cp "$APPS_BUILD/install_manifest.txt" "$STATE_DIR/apps.list"
	ln -sf /usr/sbin/vcactl /usr/sbin/vcactrl
	touch /etc/vca_config.d/config.lock; chmod 660 /etc/vca_config.d/config.lock
	chgrp -R vcausers /etc/vca_config.d /usr/lib/vca; chmod 775 /etc/vca_config.d
	systemd-tmpfiles --create /usr/lib/tmpfiles.d/vca.conf 2>/dev/null || true
	udevadm control --reload
	# deliberately NOT: systemctl enable vcactl (auto-boots nodes)
	ok "vcactl/vcactld, udev rules, config installed; vcactl.service left disabled"
	echo "Add yourself to the group: sudo usermod -aG vcausers \$USER"
}

cmd_uninstall() {
	need_root; start_log uninstall
	cmd_unload_inner
	systemctl disable --now vcactl 2>/dev/null || true
	if [ -f "$STATE_DIR/apps.list" ]; then
		xargs -r rm -f < "$STATE_DIR/apps.list"; ok "removed userspace files"
	fi
	rm -f /usr/sbin/vcactrl /etc/vca_config.d/config.lock
	rmdir /etc/vca_config.d /usr/lib/vca 2>/dev/null || true
	rm -rf "$EXTRA_DIR"; rmdir "/lib/modules/$KVER/extra" 2>/dev/null || true
	depmod -a "$KVER"; ok "removed modules"
	rm -f "$MODPROBE_CONF" "$BLACKLIST_CONF"
	udevadm control --reload
	rm -rf "$STATE_DIR"
	ok "rollback complete (group vcausers and /var/log/vca kept)"
}

# --- load / unload ---------------------------------------------------------
load_list() {
	local m
	for m in "$@"; do
		if lsmod | grep -q "^$m "; then ok "$m already loaded"; continue; fi
		dmesg_mark
		if ! modprobe "$m"; then
			fail "modprobe $m failed"; dmesg_new | tail -20
			echo "Roll back with: sudo $0 unload"; exit 1
		fi
		sleep 1
		if dmesg_bad >/dev/null; then
			fail "kernel reported a problem after loading $m:"; dmesg_new | tail -40
			echo "Roll back with: sudo $0 unload"; exit 1
		fi
		ok "$m"; dmesg_new | sed 's/^/       /' | tail -5
	done
}

cmd_load_sw() {
	need_root; start_log load-sw
	[ -d "$EXTRA_DIR" ] || die "run 'install' first"
	echo "Stage 1: software-only modules (no PCI device is bound)."
	load_list "${SW_MODULES[@]}"
	ok "stage 1 complete; kernel taint=$(cat /proc/sys/kernel/tainted)"
}

cmd_load_hw() {
	need_root; start_log load-hw
	lsmod | grep -q '^vop ' || die "run 'load-sw' first"
	echo "Stage 2: binding plx87xx_dma and plx87xx to the card."
	echo "Tip: watch 'sudo dmesg -w' in a second terminal."
	load_list "${HW_MODULES[@]}"
	sleep 3
	echo "== bound devices"
	for d in /sys/bus/pci/drivers/plx87xx/0000:* /sys/bus/pci/drivers/plx87xx_dma/0000:*; do
		[ -e "$d" ] && echo "       $(basename "$(dirname "$d")") -> $(basename "$d")"
	done
	cmd_status
}

cmd_unload_inner() {
	local m i
	local all=("${SW_MODULES[@]}" "${HW_MODULES[@]}")
	for ((i=${#all[@]}-1; i>=0; i--)); do
		m=${all[$i]}
		lsmod | grep -q "^$m " || continue
		if rmmod "$m"; then ok "rmmod $m"; else fail "rmmod $m (in use? check 'lsmod | grep $m')"; fi
	done
}
cmd_unload() { need_root; start_log unload; systemctl stop vcactl 2>/dev/null || true; cmd_unload_inner; }

cmd_enable_autoload() {
	need_root
	rm -f "$BLACKLIST_CONF"; update-initramfs -u -k "$KVER" >/dev/null 2>&1 || true
	ok "plx87xx will now autoload at boot via PCI alias + softdep"
}

# --- status / netcheck ----------------------------------------------------
cmd_status() {
	echo "== modules"; lsmod | grep -E '^(plx87xx|vop|vca_|vcablk)' || echo "       (none)"
	echo "== device nodes"; ls -l /dev/vca* /dev/vop* 2>/dev/null || echo "       (none)"
	echo "== vcactl status"
	if command -v vcactl >/dev/null; then vcactl status || warn "vcactl status returned $?"
	else warn "vcactl not installed"; fi
	echo "== taint: $(cat /proc/sys/kernel/tainted) (4096 = out-of-tree module, expected)"
}

cmd_netcheck() {
	echo "== virtio-net interfaces"
	ip -br link | grep -E '^eth|^vca' || warn "no VCA eth interfaces yet (nodes must be booted)"
	local ip okc=0
	for ip in "${NODE_IPS[@]}"; do
		if ping -c 3 -W 2 "$ip" >/dev/null 2>&1; then ok "node $ip reachable"; okc=$((okc+1))
		else fail "node $ip unreachable"; fi
	done
	[ "$okc" -eq ${#NODE_IPS[@]} ]
}

case "${1:-}" in
preflight) cmd_preflight ;;
build) cmd_build ;;
install) cmd_install ;;
load-sw) cmd_load_sw ;;
load-hw) cmd_load_hw ;;
status) cmd_status ;;
netcheck) cmd_netcheck ;;
unload) cmd_unload ;;
enable-autoload) cmd_enable_autoload ;;
uninstall) cmd_uninstall ;;
*) sed -n '2,20p' "$0"; exit 2 ;;
esac
