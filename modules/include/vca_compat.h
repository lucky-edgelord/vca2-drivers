/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * vca_compat.h - kernel API shims for building VCAC-SW on modern kernels.
 *
 * Force-included into every object via Kbuild (-include). Supported range:
 * Ubuntu 22.04 GA (5.15) through 22.04.5 HWE (6.8). Only adds wrappers;
 * it never changes struct layouts shared with userspace or the card.
 */
#ifndef _VCA_COMPAT_H_
#define _VCA_COMPAT_H_

#include <linux/version.h>

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 15, 0)
#error "vca2-drivers targets Linux >= 5.15 (Ubuntu 22.04)"
#endif

/* bus_type.uevent takes a const device since 6.3. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
#define VCA_UEVENT_CONST const
#else
#define VCA_UEVENT_CONST
#endif

/* class_create() lost its owner argument in 6.4. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
#define vca_class_create(name) class_create(name)
#else
#define vca_class_create(name) class_create(THIS_MODULE, name)
#endif

/* netif_napi_add() lost its weight argument in 6.1. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)
#define vca_netif_napi_add(dev, napi, poll, weight) \
	netif_napi_add_weight(dev, napi, poll, weight)
#else
#define vca_netif_napi_add(dev, napi, poll, weight) \
	netif_napi_add(dev, napi, poll, weight)
#endif

/* ethtool get_ringparam gained kernel_ringparam + extack in 5.17. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 17, 0)
#define VCA_RINGPARAM_EXTRA_ARGS , struct kernel_ethtool_ringparam *kring, \
				 struct netlink_ext_ack *extack
#else
#define VCA_RINGPARAM_EXTRA_ARGS
#endif

#endif /* _VCA_COMPAT_H_ */
