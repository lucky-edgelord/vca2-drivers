# Phase 1 — VCA2 driver porting matrix (Ubuntu 22.04.5)

Baseline: upstream `OpenVisualCloud/VCAC-SW` @ `d1ac0e0` (Feb 2021, last tested kernel 5.3), imported unmodified into `modules/` and `apps/`.

Method: the unmodified tree was compiled out-of-tree (`make -k ... M=$PWD VCA_CARD_ARCH=l1om KERNWARNFLAGS=`) against the real Ubuntu 22.04 header packages, with the compiler each kernel was built with:

| Target kernel | Header pkg | Compiler | Errors | Warnings |
|---|---|---|---|---|
| 22.04 GA | `linux-headers-5.15.0-204-generic` | gcc-11.4 | 32 | 9 |
| 22.04.5 HWE (default on 22.04.5) | `linux-headers-6.8.0-149-generic` (~22.04.1) | gcc-12.3 | 52 | 46 |

Plus a grep pass for deprecated APIs that don't fail the build yet. **Run `uname -r` on sugarbelle**: 22.04.5 installs the 6.8 HWE kernel by default, so 6.8 is the main target, with 5.15 kept building via `LINUX_VERSION_CODE` guards.

## Key findings (these change the plan)

1. **No host kernel patch is needed.** The only VCA-specific host hunk in `patches/` is `quirk_pex_vca_alias` (IOMMU DMA aliases for 8086:2954-2956, 2958-295A) in `drivers/pci/quirks.c`. That quirk is in mainline (it's in v6.8 `quirks.c`, so it's in both Ubuntu kernels). The other patches only touch node-side kernel `.config`, i915/MSS, or packaging.
2. **The MIC headers are already vendored.** VCAC-SW doesn't use mainline `drivers/misc/mic/`. `vop_bus`, `vca_*_bus`, and a private virtio copy (`vca_virtio*`, `vca_vringh`) all ship in-tree. The only external `#include`s that don't resolve are:
   - `<linux/vca_dev_common.h>` → `vca/common/vca_dev_common.h` (plx_main.c, plx_debugfs.c ×2, vop_main.h, vop_common.h)
   - `<linux/vop_bus.h>`, `<linux/vca_csm_bus.h>` → `vca/bus/` (plx_device.h)

   `Kbuild` already has `-I$(M)/include`, but that directory was never committed. Phase 2 only needs `modules/include/linux/` with these three forwarders. The upstream `Kbuild` also references a nonexistent `-I$(M)/../cosai`, which we drop.
3. **Some items on the pasted checklist don't occur in this source:** `ioremap_nocache`, `mmap_sem`, and `netif_rx_ni` are all absent. Most of the work is elsewhere: the bus `remove()`/`uevent()` signatures, `dma_map_ops`, the legacy `pci_*` DMA API, `set_fs`, and the block layer.
4. **There is no `vcagent` binary.** The node side is `modules/scripts/vca_agent.sh` (+ `vca_agent.service`). The host apps are `vcactl` and `vcactld` (`daemon.cpp`, the virtio-blk backend + watchdog), built with CMake + Boost (`thread`, `system`).
5. **Module set and load order differ from the plan.** The host build produces 18 `.ko`s: `vop_bus, vca_csm_bus, vca_mgr_bus, vca_mgr_extd_bus, vca_csa_bus, vca_virtio, vca_virtio_ring, vca_vringh, vca_virtio_net, vop, vca_csm, vca_mgr, vca_mgr_extd, vca_csa, plx87xx_dma, plx87xx, vcablkfe, vcablk_bckend`. Upstream's host softdep (`modules/scripts/vca_setup.sh`) is
   `softdep plx87xx pre: vca_virtio vca_csm vop vca_mgr vca_mgr_extd plx87xx_dma`
   (the `vop plx87xx_dma vca_csa` line in `buildscripts/persistent_files/vca.conf` is the node-side variant). Symbol deps (bus → virtio_ring/vringh → vop/csm/mgr → plx87xx) mean we should use `modprobe` after `depmod`, not a hand-ordered `insmod`.
6. **PCI IDs.** VCA2 NTB endpoints enumerate as Intel IDs (`8086:2954/2955/2956` nodes, `8086:2953/2958-295A` upstream ports, `8086:2952` DMA), not `10b5:`. For bring-up, check with `lspci -d 8086:` rather than `lspci -d 10b5:`.
7. **The hardest port is `dma_map_ops`.** plx87xx installs custom `dma_map_ops` on vop devices. Both Ubuntu kernels still have `CONFIG_DMA_OPS=y` and `struct device::dma_ops`, so this stays viable: include `<linux/dma-map-ops.h>` and replace `pci_map_single` with `dma_map_single`. It needs runtime validation with the IOMMU on.

## File-by-file matrix

Legend: **E15/E68** = hard error on 5.15 / 6.8. **W** = warning (becomes an error under upstream `-Werror`). **G** = grep-only (no error yet).

### Build system
| File | Issue | Fix (Phase 2) |
|---|---|---|
| `modules/Kbuild` | `-I$(M)/../cosai`; `VCA_CARD_ARCH` must be `l1om`/`k1om` (host builds use `l1om`); `-Werror` default; `-D_FORTIFY_SOURCE=2` dup of kernel's | Drop cosai, default host mode, keep `-Werror` opt-in, add `-I$(src)/include` |
| `modules/Makefile` | Needs `KERNEL_SRC`/`KERNEL_VERSION` | Default `KERNEL_SRC ?= /lib/modules/$(uname -r)/build`, add `KDIR=` |
| `modules/include/linux/` (missing) | 3 unresolved includes (finding 2) | Add forwarding headers |
| `apps/CMakeLists.txt` | `cmake_minimum_required 2.8` (CMake 3.22 warns), `MODULES_SRC` default `../ValleyVistaModules`, static Boost | Point to `../modules`, bump min version, dynamic Boost |

### Bus modules — `vca/bus/{vop,vca_csm,vca_mgr,vca_mgr_extd,vca_csa}_bus.c`
| Line | Issue | Ver | Fix |
|---|---|---|---|
| ~143 | `bus_type.remove` returns `void` (5.15+) | E15 E68 | `#if` void-returning wrapper |
| ~141 | `bus_type.uevent` takes `const struct device *` (6.3+) | E68 | `#if` const signature |
| vop_bus.c:188-197 | `dev.dma_ops`/`archdata.dma_ops` assignment | G | `set_dma_ops()`, `<linux/dma-map-ops.h>`, drop archdata path |

### plx87xx (`vca/plx87xx/`)
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| plx_boot.c:49,61 | `pci_map_single`/`pci_unmap_single` removed (5.18) | E68 | `dma_map_single(&pdev->dev, …)` |
| plx_boot.c:64-66 | `struct dma_map_ops` incomplete, moved to `<linux/dma-map-ops.h>` (5.10) | E15 E68 | include it; `const` ops |
| plx_main.c:748 | `pci_set_dma_mask` removed | E68 | `dma_set_mask_and_coherent()` |
| plx_main.c:436,1103; plx_hw.c:1279; plx_lbp.c:1043 | implicit fallthrough | W | `fallthrough;` |
| plx_lbp.c:1355,1426 | `ktime_to_timeval`/`struct timeval` removed (5.6) | E15 E68 | `ktime_to_timespec64`, `tv_nsec/1000`. Keep the wire format to the node BIOS unchanged |
| plx_procfs.c:76 | `proc_create` needs `struct proc_ops` (5.6) | E15 E68 | convert to `proc_ops` |
| plx_intr.c:292 | `pci_enable_msi` (still exists, deprecated) | G | `pci_alloc_irq_vectors(…, PCI_IRQ_MSI)` (optional) |
| plx_hw.c, plx_lbp.c, plx_main.c, plx_hw_ops_blockio.c | ~14 missing prototypes (6.8 enables `-Wmissing-prototypes`) | W68 | `static` or declare in headers |

### plx87xx_dma (`vca/plx87xx_dma/`)
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| plx_pci.c:106,109 | `pci_set_dma_mask`/`pci_set_consistent_dma_mask` | E68 | `dma_set_mask_and_coherent()` |
| plx_dma.c:754 | `pci_enable_msi` | G | optional `pci_alloc_irq_vectors` |

### vop (`vca/vop/`)
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| vop_vringh.c:1262 | `kzfree` removed (5.10) | E15 E68 | `kfree_sensitive` |
| vop_common.c (7 fns) | missing prototypes | W68 | `static`/header |
| vop_debugfs.c:173,190,510 | `-Waddress` always-true array checks | W68 | drop dead NULL checks |

### vca_virtio (`vca/vca_virtio/`)
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| vca_virtio.c:306,308 | bus `uevent` const / `remove` void | E15 E68 | as bus modules |
| vca_virtio_net.c:260 | `SKBTX_SHARED_FRAG` → `SKBFL_SHARED_FRAG` in `skb_shinfo()->flags` (5.13) | E15 E68 | version-guarded |
| vca_virtio_net.c:910 | `nf_reset` → `nf_reset_ct` (5.4) | E15 E68 | rename |
| vca_virtio_net.c:1045,1048 | `u64_stats_fetch_*_irq` removed (6.3) | E68 | non-`_irq` variants |
| vca_virtio_net.c:1396 | `strlcpy` removed (6.8) | E68 | `strscpy` |
| vca_virtio_net.c:1419,1427 | `get/put_online_cpus` removed (5.15) | E15 E68 | `cpus_read_lock/unlock` |
| vca_virtio_net.c:1448 | ethtool `get_ringparam` gained 2 args (5.17) | E68 | guarded signature |
| vca_virtio_net.c:1672 | `netif_napi_add` lost weight arg (6.1) | E68 | `netif_napi_add_weight` |
| vca_virtio_net.c:1814 | const discard to `virtio_cread_bytes` | W68 | cast/const fix |
| vca_virtio_ring.c (4 fns) | missing prototypes | W68 | `static`/header |

### vca_csm / vca_mgr / vca_mgr_extd / vca_csa
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| vca_csm_main.c:448, vca_csa_main.c:135, vca_device/vca_device.h | `class_create(THIS_MODULE, name)` → `class_create(name)` (6.4) | E68 | `#if` wrapper macro |
| vca_mgr, vca_mgr_extd | no errors on either kernel | — | build-verify only |
| include/vca_ioctl_impl.h | `access_ok` (2-arg since 5.0, already correct) | G | none |

### blockio (`vca/blockio/`, i.e. `vcablkfe` + `vcablk_bckend`)
This is the biggest rewrite. Block-layer churn between 5.3 and 6.8 is large.
| File:line | Issue | Ver | Fix |
|---|---|---|---|
| vcablk/vcablk_disk.c:36 | `<linux/genhd.h>` removed (5.18) | E68 | `<linux/blkdev.h>` |
| vcablk/vcablk_disk.c:965,973 | `alloc_disk` + `blk_mq_init_sq_queue` removed (5.15/5.14) | E15 E68 | `blk_mq_alloc_tag_set` + `blk_mq_alloc_disk` (6.8 signature takes `queue_limits`) |
| vcablk_bcknd/vcablk_bcknd_media.c:36-76 | `get_fs/set_fs/KERNEL_DS` removed (5.10 x86; `mm_segment_t` gone 6.x) | E15 E68 | `kernel_read`/`kernel_write` |
| vcablk_bcknd_media.c:108 | `memcpy_toio` missing include | E68 | `#include <linux/io.h>` |
| vcablk_bcknd.c:86, _disk.c:1022, _media.c:143 | `pr_warning` removed (5.6) | E15 E68 | `pr_warn` |
| hal_pci/*.c, vcablk_bcknd*.c | missing prototypes | W68 | headers |

### Userspace (`apps/`)
| Item | Notes |
|---|---|
| ioctl headers | Uses `vca_ioctl.h, vca_dev_common.h, vca_common.h, vca_csm_ioctl.h, vca_mgr_ioctl.h, vca_mgr_extd_ioctl.h, vcablk_bcknd_ioctl.h, vca_virtio_net.h`. All of them come straight from `modules/`, so they share ABI by construction. Phase 4 adds `-I` paths only, with no struct edits |
| Deps | `libboost-thread-dev libboost-system-dev`, `cmake`, `g++` (GCC 11/12; C++ code is pre-C++17, so expect a few `-Wdeprecated` warnings) |
| Not yet compiled | Phase 4 |

## ABI-sensitive items (do not change)
`vca_ioctl.h`, `vca_*_ioctl.h`, `vcablk_bcknd_ioctl.h`, `vca_dev_common.h` struct layouts; `plx_hw.h` doorbell/scratchpad/LUT offsets; `plx_lbp_ifc.h` (the LBP protocol to node BIOS, which includes the timestamp fields touched by the `timeval` fix); `plx_dma.h` descriptor layouts. The only planned edit in this set is the internal time conversion in `plx_lbp.c`, and it keeps the on-wire `sec/usec` encoding.

## Proposed Phase 2/3 order
1. Kbuild cleanup + `modules/include/linux/` forwarders + a `compat.h` (version shims: `class_create`, bus `remove`/`uevent`, `netif_napi_add`, ethtool ringparam, `SKBFL`).
2. bus → vca_virtio → vop → vca_csm/mgr/mgr_extd/csa → plx87xx_dma → plx87xx. These cover everything needed for vcactl + virtio-net.
3. blockio last (only needed for `vcactl blockio`/virtio-blk boot, and it's the largest rewrite).
4. Gate: zero errors and zero warnings with `-Werror` on both 5.15/gcc-11 and 6.8/gcc-12, then `modinfo` + `modpost` with no unresolved symbols.

## Status (Phase 2/3)

| Target | Result |
|---|---|
| 5.15.0-204-generic / gcc-11 (primary) | **18/18 modules, 0 errors, 0 warnings with `-Werror`**, no unresolved symbols at modpost |
| 6.8.0-149 HWE / gcc-12 | All API breaks fixed; ~40 `-Wmissing-prototypes`/`-Waddress` lint items remain (deferred) |

Build: `make -C modules` (defaults to the running kernel), or `tools/build-check.sh /lib/modules/$(uname -r)/build`.

Behavioural notes from the port:
- `vcablkfe`: the legacy `alloc_disk` + `blk_mq_init_sq_queue` path is now `blk_mq_alloc_tag_set` + `blk_mq_alloc_disk`, keeping the same depth (128), flags and minors. The tag set is now freed on destroy (upstream leaked it), and `add_disk()` failure is propagated.
- `vcablk_bckend`: `set_fs(KERNEL_DS)` is removed; file I/O goes straight through `kernel_read`/`kernel_write`.
- `plx87xx` LBP set-time still sends milliseconds in the same bitfield; only the internal conversion changed (`timespec64`).
- `plx87xx` probe sets only the streaming DMA mask (`dma_set_mask`), as upstream did. `plx87xx_dma` sets both.
- Pre-existing quirk, left as-is: `vcablk_bcknd_media.c` uses `memcpy_toio` for the read direction on RAM-backed media (harmless on x86).

## Status (Phase 4/5)

- `vcactl` + `vcactld` build with **0 errors/warnings** under upstream `-Wall -Werror` using gcc-11 against Ubuntu 22.04's Boost 1.74 (extracted from the jammy packages). Boost is linked statically.
  - `CMakeLists.txt`: default `MODULES_SRC=../modules`, `OS=UBUNTU`, cmake ≥ 3.10, and `Boost_USE_STATIC_RUNTIME OFF`. Boost ≥ 1.70 CMake configs reject that setting, so upstream failed at configure time on 22.04.
  - `vcactrl.cpp`: missing `<stdarg.h>`. `vcassd_common.c`: exact-size `strncpy` replaced by `memcpy` (gcc-11 `-Wstringop-truncation`).
  - The ioctl headers come straight from `modules/`, so they match the kernel modules by construction.
- `vop_debugfs.c`: removed three always-true array NULL checks (gcc ≥ 12 `-Waddress`). Modules are now clean on 5.15 with gcc-11 **and** gcc-13.
- `tools/vca-bringup.sh` (runbook: `docs/BRINGUP.md`): build/install/uninstall was tested end-to-end in a sandbox against 5.15.0-204 headers. `modprobe --show-depends plx87xx` resolves the full chain, and uninstall leaves only the `vcausers` group and depmod indexes behind. Loading on real hardware is untested.

## Status (node image + runtime validation)

- `tools/build-node-image.sh` builds upstream's "volatile-bm" layout. That is a bare FAT image containing:
  - standalone GRUB `EFI/BOOT/BOOTX64.EFI`, whose memdisk config loads `(hd0)/grub.cfg`
  - `vmlinuz-<kver>`
  - `vca_initramfs.img`, which is the whole jammy rootfs as a zstd cpio (upstream's NOLOOP variant: `/init` → systemd, running from tmpfs)

  Node configuration mirrors upstream `vca_setup.sh card` and `archive_scripts`: card softdep, `97-eth_up.rules` → `vca_eth_cfg.sh`, `vca_agent.service`, `e1000e` blacklist, `net.ifnames=0`.
- **QEMU/OVMF validation on Ubuntu's real `5.15.0-204-generic` kernel:** the image boots through GRUB into the kernel and initramfs. Inside it, every module was `insmod`ed and then `rmmod`ed:
  - host set: 17 modules
  - node set: 15 modules
  - result: 0 failures, 0 left loaded, no `WARNING`/`BUG`/`Call Trace`/unknown symbols
- `vca_csm` and `vca_csa` both register class `vca`, so they are mutually exclusive (host vs node), the same as upstream.
- Not testable here: the full `debootstrap` rootfs (the sandbox's tar policy rejects absolute symlinks), and everything involving the real card.
- Open risk: the LBP ramdisk path has no explicit size cap in the driver, but the node BIOS may have one. Upstream images were roughly 200–400 MB. If a boot fails during transfer, trim the rootfs.
