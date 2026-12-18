/*
 * Copyright (c) 2026 The thenar authors
 * SPDX-License-Identifier: MIT-0
 */

#ifndef THENAR_USB_DEVICE_H_
#define THENAR_USB_DEVICE_H_

#include <zephyr/usb/usbd.h>

/* Set up and enable the USB device with every class instance in the build. Returns 0 on success. */
int thenar_usb_enable(void);

/* Each message from the USB stack (suspend, resume, configuration...). Weak: an app that wants them defines it. */
void thenar_usb_event(const struct usbd_msg *msg);

#endif
