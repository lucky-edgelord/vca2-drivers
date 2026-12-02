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

## 5. Boot a node and test the network
Node OS images are a separate step (not built yet). Once you have one:
```bash
vcactl boot 0 0 <image>      # card 0, cpu 0
vcactl wait 0 0
sudo tools/vca-bringup.sh netcheck   # pings 172.32.{1,2,3}.1
```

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
