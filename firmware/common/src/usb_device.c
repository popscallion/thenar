/*
 * Copyright (c) 2026 The thenar authors
 * Copyright (c) 2023 Nordic Semiconductor ASA
 * SPDX-License-Identifier: Apache-2.0
 *
 * The USB device shared by every thenar app: descriptors, one full-speed configuration, every class instance the
 * build enables.
 * Adapted from Zephyr's samples/subsys/usb/common/sample_usbd_init.c (Copyright (c) 2023 Nordic Semiconductor ASA,
 * Apache-2.0).
 */

#include <zephyr/device.h>
#include <zephyr/logging/log.h>
#include <zephyr/usb/usbd.h>

#include "uf2_bootloader.h"
#include "usb_device.h"

LOG_MODULE_REGISTER(usb_device, LOG_LEVEL_INF);

/*
 * 0x1209/0x0001 is a pid.codes test ID: fine for a prototype on a desk, never for anything distributed. A device that
 * ships needs an ID of its own.
 */
#define USB_VID 0x1209
#define USB_PID 0x0001

USBD_DEVICE_DEFINE(thenar_usbd, DEVICE_DT_GET(DT_NODELABEL(zephyr_udc0)), USB_VID, USB_PID);

USBD_DESC_LANG_DEFINE(desc_lang);
USBD_DESC_MANUFACTURER_DEFINE(desc_mfr, "thenar");
/* Each app names itself: its CMakeLists.txt defines THENAR_USB_PRODUCT. */
#ifndef THENAR_USB_PRODUCT
#error "define THENAR_USB_PRODUCT, the USB product name, in the app's CMakeLists.txt"
#endif
USBD_DESC_PRODUCT_DEFINE(desc_product, THENAR_USB_PRODUCT);
USBD_DESC_CONFIG_DEFINE(desc_fs_config, "Full-Speed Configuration");

/* Bus-powered, no remote wakeup, 100 mA. */
USBD_CONFIGURATION_DEFINE(fs_config, 0, 50, &desc_fs_config);

/* An app may define this to hear the USB stack's messages (suspend, resume, ...); by default nothing listens. */
__weak void thenar_usb_event(const struct usbd_msg *msg)
{
	ARG_UNUSED(msg);
}

static void usb_message(struct usbd_context *const ctx, const struct usbd_msg *const msg)
{
	ARG_UNUSED(ctx);

	uf2_bootloader_on_usb_msg(msg);
	thenar_usb_event(msg);
}

int thenar_usb_enable(void)
{
	int err;

	err = usbd_add_descriptor(&thenar_usbd, &desc_lang);
	if (!err) {
		err = usbd_add_descriptor(&thenar_usbd, &desc_mfr);
	}
	if (!err) {
		err = usbd_add_descriptor(&thenar_usbd, &desc_product);
	}
	if (!err) {
		err = usbd_add_configuration(&thenar_usbd, USBD_SPEED_FS, &fs_config);
	}
	if (!err) {
		err = usbd_register_all_classes(&thenar_usbd, USBD_SPEED_FS, 1, NULL);
	}
	if (err) {
		LOG_ERR("USB device setup failed (%d)", err);
		return err;
	}

	/* Several classes, each with an Interface Association Descriptor: say so in the device descriptor. */
	usbd_device_set_code_triple(&thenar_usbd, USBD_SPEED_FS, USB_BCC_MISCELLANEOUS, 0x02, 0x01);

	err = usbd_msg_register_cb(&thenar_usbd, usb_message);
	if (!err) {
		err = usbd_init(&thenar_usbd);
	}
	if (!err) {
		err = usbd_enable(&thenar_usbd);
	}
	if (err) {
		LOG_ERR("USB device enable failed (%d)", err);
	}
	return err;
}
