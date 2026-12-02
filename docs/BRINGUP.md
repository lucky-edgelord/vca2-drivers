# VCA2 bring-up on sugarbelle (Ubuntu Server 22.04.5, 5.15 GA kernel)

Everything goes through `tools/vca-bringup.sh`, which logs each step to `/var/log/vca-bringup/`. Stop at the first `[FAIL]` and send the log.

## 0. One-time OS prep
```bash
uname -r                     # must be 5.15.0-*-generic
sudo apt install -y build-essential linux-headers-$(uname -r) git cmake \
  libboost-thread-dev libboost-system-dev pciutils kmod mokutil
git clone https://github.com/lucky-edgelord/vca2-drivers && cd vca2-drivers
```

## 1. Preflight (read-only)
```bash
sudo tools/vca-bringup.sh preflight
```
Checks the kernel and headers, **Secure Boot** (it must be off, or the modules must be MOK-signed), whether the VCA PCI IDs are present (expects nodes `8086:2954/2955/2956`), PCIe link status, IOMMU, and build dependencies.

## 2. Build and install
```bash
tools/vca-bringup.sh build
sudo tools/vca-bringup.sh install
sudo usermod -aG vcausers $USER    # re-login afterwards
```
`install` writes `/etc/modprobe.d/vca-bringup-blacklist.conf` **first**. This stops udev from auto-loading `plx87xx`/`plx87xx_dma` at boot until you have proven them stable. It also installs the modules to `/lib/modules/$(uname -r)/extra/vca`, the softdep in `/etc/modprobe.d/vca.conf`, `vcactl`/`vcactld`, the udev rules and `/etc/vca_config.d/`. `vcactl.service` (auto-boot) is **not** enabled.

## 3. Stage 1: software modules (no hardware touched)
```bash
sudo tools/vca-bringup.sh load-sw
```
Loads the bus, virtio, vop, csm, mgr and blockio modules one at a time, checking `dmesg` after each for Oops, BUG, Call Trace, DMAR/IOMMU faults or AER errors.

## 4. Stage 2: bind the card
In a second terminal, run `sudo dmesg -w`. Then:
```bash
sudo tools/vca-bringup.sh load-hw
```
This loads `plx87xx_dma` and then `plx87xx`, and shows which PCI functions each driver bound and the `vcactl status` output. Expected result: three nodes, each reporting a BIOS state (e.g. `bios_up`/`bios_ready`).

## 5. Build the node OS image and boot the nodes
```bash
sudo tools/build-node-image.sh          # ~5-15 min, output in build/node-image/
IMG=$(ls build/node-image/vca_node_ubuntu22.04_k*.img)
for n in 0 1 2; do vcactl boot 0 $n "$IMG" && vcactl wait 0 $n; done
sudo tools/vca-bringup.sh netcheck      # pings 172.32.{1,2,3}.1
ssh root@172.32.1.1
```
The image runs Ubuntu 22.04 on the same 5.15 kernel as the host, entirely from RAM, so nothing persists across node reboots. It uses the same 18 modules, loading `vca_csa` instead of the host-only `vca_csm`/`vca_mgr*`. Root login is by your SSH key; pass `--root-password` to also allow a password.

## Rollback
```bash
sudo tools/vca-bringup.sh unload      # remove modules from the running kernel
sudo tools/vca-bringup.sh uninstall   # remove everything 'install' added
```
If the box hangs during `load-hw`, power-cycle it. Because of the blacklist, the next boot will **not** load the driver.

## After validation
```bash
sudo tools/vca-bringup.sh enable-autoload   # let plx87xx autoload at boot
sudo systemctl enable --now vcactl          # optional: upstream auto-boot service
```
