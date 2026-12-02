# agent_install.md — VCA2 bring-up instructions for an AI agent

You are an agent with a shell on **sugarbelle**: an HPE ProLiant DL380 Gen9 with 2× Xeon E5-2698 v3, Ubuntu Server 22.04.5 on the 5.15 GA kernel, and one Intel VCA2 card (VCA1585LMV, 3× Xeon E3-1585L v5 nodes behind a PLX PEX87xx switch). Your job is to install the drivers from this repository, bring the card up, and boot all three nodes onto the virtual Ethernet link. Work through the phases in order. Each phase lists what you run, what success looks like, and when you stop.

## Hard rules

1. **Stop on the first failure.** If any command prints `[FAIL]` or `ERROR:`, a kernel log shows `BUG:`/`Oops`/`Call Trace`/`DMAR` fault/`AER` error, or something doesn't match "Success looks like", stop and report (see *Reporting*). Do not improvise fixes to kernel code, and do not retry hardware steps in a loop.
2. **Never run these `vcactl` commands:** `update-EEPROM`, `update-BIOS`, `recover-BIOS`, `set-BIOS-cfg`, `update-MAC`, `update-SN`, `clear-SMB-event-log`, `pwrbtn-long`, or `blockio` with RW to a host disk. They can brick the card, change its identity, or destroy data.
3. **Ask the human before:**
   - any reboot or power action on sugarbelle
   - changing BIOS/RBSU settings (only a human can do it)
   - `tools/vca-bringup.sh enable-autoload`
   - `systemctl enable vcactl`
   - any `apt` operation that changes the kernel
4. Only use `tools/vca-bringup.sh unload` / `uninstall` to roll back. Do not `rm` files under `/lib/modules` by hand.
5. Run everything from the repository root. Keep every log under `/var/log/vca-bringup/`, and include the relevant ones in your report.

## Phase 0: Get the repository and check the OS
```bash
cd ~ && git clone https://github.com/lucky-edgelord/vca2-drivers.git 2>/dev/null || (cd vca2-drivers && git pull)
cd ~/vca2-drivers
uname -r
cat /etc/os-release | head -2
```
**Success looks like:** `uname -r` is `5.15.0-<n>-generic` and the OS is Ubuntu 22.04.x.
- If the kernel is `6.x`, **stop and ask the human**. The HWE kernel is installed and the drivers are only validated on 5.15. The fix is `sudo apt install linux-generic` plus selecting 5.15 in GRUB, which needs a reboot and therefore a human.

Then:
```bash
sudo apt update
sudo apt install -y build-essential linux-headers-$(uname -r) git cmake \
  libboost-thread-dev libboost-system-dev pciutils kmod mokutil
```

## Phase 1: Preflight (read-only)
```bash
sudo tools/vca-bringup.sh preflight
```
**Success looks like:**
- the kernel is 5.15 and headers are present
- `Secure Boot off`
- the VCA devices are listed, including **3 node endpoints (2954/2955/2956)**
- no VCA modules are loaded yet

Stop and ask the human if:
- Secure Boot is ON. They must disable it in RBSU (System Configuration → BIOS/Platform Configuration → Server Security → Secure Boot) or provide a MOK signing key.
- No VCA PCI IDs are visible. They need to check card seating, the auxiliary power cable, the riser, and enable the 64-bit/above-4G BAR option in RBSU.
- Fewer than 3 node endpoints appear. Report the `lspci` lines.

## Phase 2: Build
```bash
tools/vca-bringup.sh build
```
**Success looks like:**
- `[ OK ] 18 modules built`
- `vcactl/vcactld built in .../build/apps/bin`
- no compiler `error:` lines

## Phase 3: Install (autoload stays blocked)
```bash
sudo tools/vca-bringup.sh install
sudo usermod -aG vcausers "$USER"
```
**Success looks like:** four `[ OK ]` lines: autoload blacklisted, 18 modules installed, `vca.conf` written, userspace installed with `vcactl.service` left disabled.

## Phase 4: Stage 1, software modules (no hardware touched)
```bash
sudo tools/vca-bringup.sh load-sw
```
**Success looks like:** 15 `[ OK ]` module lines (vop_bus … vcablkfe), then `stage 1 complete`. Taint value 4096 is expected because these are out-of-tree modules.

## Phase 5: Stage 2, bind the card
First start a kernel log capture:
```bash
sudo dmesg -w > /tmp/dmesg-loadhw.txt 2>&1 &
DMESG_PID=$!
sudo tools/vca-bringup.sh load-hw
sleep 10; kill $DMESG_PID
```
**Success looks like:**
- `[ OK ] plx87xx_dma` and `[ OK ] plx87xx`
- bound devices are listed under `plx87xx` and `plx87xx_dma`
- `/dev/vca*` nodes exist
- `vcactl status` lists **3 nodes**, each in a BIOS state such as `bios_up` or `bios_ready`, not `link_down` or `error`

If a node shows `bios_down` or `link_down`, wait 60 s and run `vcactl status` again. If it is still wrong, stop and report. If the shell hangs or the machine stops responding, tell the human it needs a power cycle. Because of the blacklist, the next boot will **not** load the driver again.

## Phase 6: Build the node OS image
```bash
sudo tools/build-node-image.sh
```
This takes 5–15 minutes and downloads about 300 MB from archive.ubuntu.com.

**Success looks like:**
- it ends with `==> done: .../build/node-image/vca_node_ubuntu22.04_k<kver>.img`
- the `mdir` listing shows `EFI/BOOT/BOOTX64.EFI`, `grub.cfg`, `vmlinuz-<kver>` and `vca_initramfs.img`

Access to the nodes: the script installs the invoking user's `~/.ssh/id_*.pub` as root's key. If that user has no key, create one first with `ssh-keygen -t ed25519`, or pass `--ssh-key FILE`.

## Phase 7: Boot the nodes and test the network
```bash
IMG=$(ls build/node-image/vca_node_ubuntu22.04_k*.img)
vcactl boot 0 0 "$IMG"
vcactl wait 0 0          # blocks until the node OS reports ready
vcactl status
```
**Success looks like:** node 0 reaches `os_ready` or `net_device_ready`.

Then boot the other two nodes:
```bash
vcactl boot 0 1 "$IMG" && vcactl wait 0 1
vcactl boot 0 2 "$IMG" && vcactl wait 0 2
sudo tools/vca-bringup.sh netcheck
ssh root@172.32.1.1 'uname -r; lscpu | grep "Model name"'
```
**Success looks like:**
- `netcheck` reports all three nodes reachable at 172.32.1.1, 172.32.2.1 and 172.32.3.1
- ssh shows the node kernel and `Intel(R) Xeon(R) CPU E3-1585L v5`

If a node gets stuck in `booting`, wait up to 3 minutes before reporting.

## Phase 8: Stop and report

Report the results and **ask the human** whether to make the setup permanent. Do not do either of these without a yes:
- `sudo tools/vca-bringup.sh enable-autoload`
- `sudo systemctl enable --now vcactl`

## Rollback (any time)
```bash
sudo tools/vca-bringup.sh unload      # removes the modules from the running kernel
sudo tools/vca-bringup.sh uninstall   # removes everything that install added
```
If `unload` fails because a module is in use, run `vcactl reset 0 0` (and the same for 0 1 and 0 2) first, then retry once.

## Reporting
On success or on a stop, report:
1. the phase reached and the exact command that failed, if any
2. `uname -r`, plus `lspci -nn | grep -E '8086:29|10b5:87'`
3. the last log in `/var/log/vca-bringup/`, plus the last 100 lines of `dmesg`
4. the output of `vcactl status`
5. anything the human needs to do (BIOS setting, power cycle, cable)

## Background (for judgement calls)
- **Source.** Upstream is OpenVisualCloud/VCAC-SW at d1ac0e0, ported to Linux 5.15. Details are in `docs/PORTING_MATRIX.md`, and the human-oriented runbook is `docs/BRINGUP.md`.
- **What has been tested off-hardware.**
  - All 18 modules compile cleanly under `-Werror` against Ubuntu 5.15.0-204.
  - All of them load and unload with no kernel warnings on the real Ubuntu 5.15.0-204 kernel under QEMU, in both the host set and the node set.
  - The node image's UEFI boot chain (GRUB → kernel → initramfs `/init`) boots under OVMF.
- **What has NOT been tested.**
  - Anything involving the real card: PLX link, DMA, LBP boot, virtio-net.
  - The full `debootstrap` rootfs, which could not be built in the build sandbox.
  
  Expect the first problems in Phases 5–7.
- **Host vs node modules.** `vca_csm`, `vca_mgr` and `vca_mgr_extd` are host-only, and `vca_csa` is node-only. `vca_csm` and `vca_csa` both register the `vca` class, so they must never be loaded together; a "File exists" error from `vca_csa` on the host means exactly that.
- **Node networking.** The host writes an `ip`-command script into each node's sysfs (`net_config`), and the node runs it from a udev rule on `eth0`. Default addressing is node `172.32.N.1/24` and host `172.32.N.254` (`/etc/vca_config.d/vca_config.xml`).
