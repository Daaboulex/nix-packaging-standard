from __future__ import annotations

import shlex
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from test_driver.machine import QemuMachine

GADGETS = "/sys/kernel/config/usb_gadget"

# A vendor's own HID report: 64 bytes in and 64 bytes out.
REPORT = "0600ff0901a1010902150026ff00750895408102090395409102c0"


@dataclass(frozen=True)
class Device:
    gadget: str
    path: str
    node: str
    hidraw: str


class Ports:
    """The machine's virtual USB ports, which the kernel's dummy_hcd provides."""

    def __init__(self, machine: QemuMachine):
        self.machine = machine
        self.plugged = 0

    def plug(
        self, vendor: str, product: str, name: str = "std device", hid: bool = True
    ) -> Device:
        """Plug in a device of that vendor and product, and wait until udev is done with it."""
        self.plugged += 1
        serial = f"std{self.plugged}"
        gadget = f"{GADGETS}/{serial}"
        function = "hid.std" if hid else "SourceSink.std"
        self.machine.wait_until_succeeds(f"test -d {GADGETS}")
        steps = [
            f"mkdir {gadget}",
            f"cd {gadget}",
            f"echo 0x{vendor} > idVendor",
            f"echo 0x{product} > idProduct",
            "mkdir strings/0x409 configs/c.1",
            f"echo {serial} > strings/0x409/serialnumber",
            f"printf %s {shlex.quote(name)} > strings/0x409/product",
            f"mkdir functions/{function}",
        ]
        if hid:
            escaped = "".join(
                f"\\x{REPORT[at : at + 2]}" for at in range(0, len(REPORT), 2)
            )
            steps += [
                f"echo 64 > functions/{function}/report_length",
                f"printf '{escaped}' > functions/{function}/report_desc",
            ]
        steps += [
            f"ln -s functions/{function} configs/c.1/",
            "cat ../*/UDC > /tmp/std-usb-taken",
            "ls /sys/class/udc | grep -vxFf /tmp/std-usb-taken | sed -n 1p > UDC",
        ]
        self.machine.succeed(" && ".join(steps))
        path = self.machine.wait_until_succeeds(
            f"dirname $(grep -lx {serial} /sys/bus/usb/devices/*/serial)", timeout=60
        ).strip()
        hidraw = ""
        if hid:
            hidraw = self.machine.wait_until_succeeds(
                f"basename $(ls -d {path}/*/*/hidraw/hidraw*)", timeout=60
            ).strip()
        self.machine.succeed(
            f"udevadm wait --timeout=60 {path}" + (f" /dev/{hidraw}" if hid else "")
        )
        self.machine.succeed("udevadm settle")
        node = self.machine.succeed(
            f"udevadm info --query=property --property=DEVNAME --value {path}"
        ).strip()
        return Device(gadget, path, node, f"/dev/{hidraw}" if hid else "")

    def unplug(self, device: Device) -> None:
        """Take the device out, and wait until its node is gone."""
        self.machine.succeed(
            f"cd {device.gadget} && echo > UDC && rm configs/c.1/*.std"
            f" && rmdir configs/c.1 functions/* strings/0x409 && cd .. && rmdir {device.gadget}"
        )
        self.machine.wait_until_fails(f"test -e {device.node}", timeout=60)

    def opens(self, user: str, node: str) -> bool:
        """Whether that user can read and write the node."""
        self.machine.succeed(f"test -e {node}")
        status, _ = self.machine.execute(f"runuser -u {user} -- sh -c 'exec 3<>{node}'")
        return status == 0
