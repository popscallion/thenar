/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_USB_DEVICE_H_
#define SYNDACTYL_USB_DEVICE_H_

#include <zephyr/usb/usbd.h>

/* Set up and enable the USB device with every class instance in the build. Returns 0 on success. */
int syndactyl_usb_enable(void);

#endif
