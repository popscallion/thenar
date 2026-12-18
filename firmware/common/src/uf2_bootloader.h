/*
 * Copyright (c) 2026 The thenar authors
 * SPDX-License-Identifier: MIT-0
 */

#ifndef THENAR_UF2_BOOTLOADER_H_
#define THENAR_UF2_BOOTLOADER_H_

#include <zephyr/usb/usbd_msg.h>

/* Pass every USB device message here; a 1200-baud touch of the serial console restarts the board into its bootloader. */
void uf2_bootloader_on_usb_msg(const struct usbd_msg *msg);

#endif
