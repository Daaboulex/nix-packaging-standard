from __future__ import annotations

import json
import re
import shlex
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import TYPE_CHECKING, Any, TypeVar

if TYPE_CHECKING:
    from test_driver.machine import QemuMachine

Found = TypeVar("Found")


@dataclass(frozen=True)
class Window:
    app: str
    title: str
    active: bool
    frame: tuple[int, int, int, int]
    handle: str


class Desktop:
    """The session of the logged-in user, asked the same way on every desktop."""

    ANSWERS: str
    TRAY_ANSWERS = (
        "busctl --user get-property org.kde.StatusNotifierWatcher"
        " /StatusNotifierWatcher org.kde.StatusNotifierWatcher"
        " IsStatusNotifierHostRegistered | grep -F 'b true'"
    )

    def __init__(self, machine: QemuMachine, user: str, uid: int):
        self.machine = machine
        self.user = user
        self.uid = uid
        self.starts = 0

    def ready(self) -> None:
        """Wait until the user is logged in and the desktop answers."""
        self.machine.wait_for_file(f"/run/user/{self.uid}/bus")
        self.machine.wait_for_unit("default.target", self.user)
        self._until(
            lambda: self._ask(self.ANSWERS)[0] == "0",
            lambda: f"the desktop does not answer {self.ANSWERS}",
            900,
        )

    def windows(self) -> list[Window]:
        raise NotImplementedError

    def activate(self, app: str) -> None:
        raise NotImplementedError

    def close(self, app: str) -> None:
        raise NotImplementedError

    def _in_session(self, command: str) -> str:
        return f"su - {self.user} -c {shlex.quote(f'XDG_RUNTIME_DIR=/run/user/{self.uid} {command}')}"

    def _unit(self, options: str, command: str) -> str:
        return self._in_session(
            f"systemd-run --user --quiet --setenv=PATH {options} -- sh -c {shlex.quote(command)}"
        )

    def _ask(self, command: str) -> tuple[str, str]:
        """The status a command in the session ends with, and what it prints."""
        # why: systemd-run calls a failed unit a success once the failed units are reset, as a starting desktop does
        said = self.machine.execute(
            self._unit(
                "--collect --wait --pipe", f"({command}\n); printf '\\n%s\\n' $?"
            )
        )[1]
        output, _, status = said.removesuffix("\n").rpartition("\n")
        return status, output

    def run(self, command: str) -> str:
        """Run a command in the session and return what it prints. A command that fails fails the test."""
        status, output = self._ask(command)
        assert status == "0", (
            f"{command} ended with status {status or 'unknown'} and printed {output!r}"
        )
        return output

    def start(self, command: str) -> None:
        """Start a program in the session and leave it running, also when it goes on in another process. Its output goes to the journal."""
        self.starts += 1
        self.machine.succeed(
            self._unit(
                f"--unit={self._last_start()} --property=ExitType=cgroup",
                f"exec {command}",
            )
        )

    def stop(self) -> None:
        """End the program that was started last, with every process it left."""
        self.run(f"systemctl --user stop {self._last_start()}")

    def _last_start(self) -> str:
        return f"std-started-{self.starts}"

    def _start_failed(self) -> str:
        """What the program that was started last said, when it has failed."""
        unit = self._last_start()
        if self._ask(f"systemctl --user --quiet is-failed {unit}")[0] != "0":
            return ""
        said = self.machine.succeed(
            f"journalctl --sync && journalctl --output=cat --lines=20 _SYSTEMD_USER_UNIT={unit}.service"
        )
        return f"and the program that was started has failed. It said:\n{said}"

    def _json(self, command: str) -> Any:
        return json.loads(self.run(command))

    def matching(self, app: str) -> list[Window]:
        """The windows whose app id or class matches the pattern, upper and lower case alike."""
        return [
            window
            for window in self.windows()
            if re.search(app, window.app, re.IGNORECASE)
        ]

    def _until(
        self,
        look: Callable[[], Found],
        missing: Callable[[], str],
        timeout: float,
        hopeless: Callable[[], str] = lambda: "",
    ) -> Found:
        limit = time.monotonic() + timeout
        while not (found := look()):
            if reason := hopeless():
                raise AssertionError(f"{missing()} {reason}")
            if time.monotonic() > limit:
                raise AssertionError(f"{missing()} after {timeout:g} seconds")
            time.sleep(1)
        return found

    def _drawn(self, window: Window) -> bool:
        return all(window.frame[2:])

    def wait_for_window(self, app: str, timeout: float = 120) -> Window:
        """Wait until a window of the app is open and has a size, and return it. A started program that fails ends the wait."""
        return self._until(
            lambda: [window for window in self.matching(app) if self._drawn(window)],
            lambda: f"no window of {app}, the open ones are {self.windows()},",
            timeout,
            self._start_failed,
        )[0]

    def wait_until_closed(self, app: str, timeout: float = 60) -> None:
        """Wait until no window of the app is open."""
        self._until(
            lambda: not self.matching(app),
            lambda: f"{self.matching(app)} still open",
            timeout,
        )

    def wait_until_active(self, app: str, timeout: float = 60) -> None:
        """Wait until a window of the app has the focus."""
        self._until(
            lambda: any(window.active for window in self.matching(app)),
            lambda: f"{app} has no focus, {self.active()} has it,",
            timeout,
        )

    def wait_for_tray_item(self, item: str, timeout: float = 60) -> None:
        """Wait until the item with this id is in the desktop's tray. A started program that fails ends the wait."""
        self._until(
            lambda: item in self.tray(),
            lambda: f"no tray item {item}, the tray has {self.tray()},",
            timeout,
            self._start_failed,
        )

    def active(self) -> Window | None:
        """The window that has the focus."""
        return next((window for window in self.windows() if window.active), None)

    def tray(self) -> list[str]:
        """The ids of the items in the desktop's tray."""
        watcher = "org.kde.StatusNotifierWatcher /StatusNotifierWatcher org.kde.StatusNotifierWatcher"
        items = self._json(
            f"busctl --user --json=short get-property {watcher} RegisteredStatusNotifierItems"
        )["data"]
        found = []
        for item in items:
            bus, _, path = item.partition("/")
            found.append(
                self._json(
                    f"busctl --user --json=short get-property {bus} /{path or 'StatusNotifierItem'}"
                    " org.kde.StatusNotifierItem Id"
                )["data"]
            )
        return found


class Gnome(Desktop):
    WINDOWS = "global.get_window_actors().map(a => a.meta_window)"
    CALL = (
        "busctl --user --json=short call org.gnome.Shell /org/gnome/Shell"
        " org.gnome.Shell Eval s "
    )
    ANSWERS = CALL + "Main.layoutManager._startingUp | grep -F '[true,\"false\"]'"

    def _eval(self, script: str) -> Any:
        ok, answer = self._json(self.CALL + shlex.quote(script))["data"]
        assert ok, f"GNOME Shell refused {script}: {answer}"
        return json.loads(answer) if answer else None

    def ready(self) -> None:
        super().ready()
        self.machine.send_key("esc")

    def windows(self) -> list[Window]:
        listed = self._eval(
            f"{self.WINDOWS}.map(w => {{ const f = w.get_frame_rect(); return ["
            "w.get_wm_class() || '', w.get_title() || '', w.has_focus(),"
            " [f.x, f.y, f.width, f.height], String(w.get_id())]; })"
        )
        return [
            Window(app, title, active, tuple(frame), handle)
            for app, title, active, frame, handle in listed
        ]

    def _each(self, app: str, action: str) -> None:
        wanted = json.dumps([window.handle for window in self.matching(app)])
        self._eval(
            f"{self.WINDOWS}.filter(w => {wanted}.includes(String(w.get_id()))).forEach(w => w.{action}(global.get_current_time()))"
        )

    def activate(self, app: str) -> None:
        self._each(app, "activate")

    def close(self, app: str) -> None:
        self._each(app, "delete")


class Plasma(Desktop):
    ANSWERS = Desktop.TRAY_ANSWERS

    def _handles(self) -> list[str]:
        return self.run("kdotool search --class .").split()

    def windows(self) -> list[Window]:
        front = self.run("kdotool getactivewindow || true").strip()
        found = []
        for handle in self._handles():
            app = self.run(f"kdotool getwindowclassname {handle}").strip()
            title = self.run(f"kdotool getwindowname {handle}").strip()
            told = self.run(f"kdotool getwindowgeometry {handle}")
            numbers = [
                round(float(number))
                for line in told.splitlines()
                if re.match(r"\s*(Position|Geometry):", line)
                for number in re.findall(r"-?\d+(?:\.\d+)?", line)
            ]
            if len(numbers) != 4:
                assert handle not in self._handles(), (
                    f"kdotool gives no position and size for the open window {app}: {told}"
                )
                continue
            left, top, wide, tall = numbers
            found.append(
                Window(app, title, handle == front, (left, top, wide, tall), handle)
            )
        return found

    def activate(self, app: str) -> None:
        for window in self.matching(app):
            self.run(f"kdotool windowactivate {window.handle}")

    def close(self, app: str) -> None:
        for window in self.matching(app):
            self.run(f"kdotool windowclose {window.handle}")


class Sway(Desktop):
    ANSWERS = "swaymsg -t get_version"

    def windows(self) -> list[Window]:
        found = []

        def walk(node: dict[str, Any]) -> None:
            if node.get("pid"):
                frame = node["rect"]
                x11 = node.get("window_properties") or {}
                found.append(
                    Window(
                        node.get("app_id") or x11.get("class") or "",
                        node.get("name") or "",
                        bool(node.get("focused")),
                        (frame["x"], frame["y"], frame["width"], frame["height"]),
                        str(node["id"]),
                    )
                )
            for child in node.get("nodes", []) + node.get("floating_nodes", []):
                walk(child)

        walk(self._json("swaymsg --raw -t get_tree"))
        return found

    def _each(self, app: str, action: str) -> None:
        for window in self.matching(app):
            self.run(f"swaymsg '[con_id={window.handle}] {action}'")

    def activate(self, app: str) -> None:
        self._each(app, "focus")

    def close(self, app: str) -> None:
        self._each(app, "kill")


class X11(Desktop):
    def _listed(self) -> list[list[str]]:
        return [line.split(maxsplit=2) for line in self.run("wmctrl -lx").splitlines()]

    def windows(self) -> list[Window]:
        front = self.run("xdotool getactivewindow 2>/dev/null || true").strip()
        found = []
        for handle, _, rest in self._listed():
            app, _, title = re.split(
                rf"\s+({self.machine.name}|N/A)\s?", rest, maxsplit=1
            )
            # why: wmctrl -G counts the title bar twice and names a place that much too low
            status, told = self._ask(f"xdotool getwindowgeometry --shell {handle}")
            if status != "0":
                assert handle not in [listed[0] for listed in self._listed()], (
                    f"xdotool gives no position and size for the open window {app}: {told}"
                )
                continue
            place = dict(line.split("=", 1) for line in told.splitlines())
            left, top, wide, tall = (
                int(place[side]) for side in ("X", "Y", "WIDTH", "HEIGHT")
            )
            found.append(
                Window(
                    app,
                    title,
                    front.isdigit() and int(front) == int(handle, 16),
                    (left, top, wide, tall),
                    handle,
                )
            )
        return found

    def activate(self, app: str) -> None:
        for window in self.matching(app):
            self.run(f"wmctrl -i -a {window.handle}")

    def close(self, app: str) -> None:
        for window in self.matching(app):
            self.run(f"wmctrl -i -c {window.handle}")


class Cinnamon(X11):
    ANSWERS = (
        "busctl --user --json=short call org.Cinnamon /org/Cinnamon org.Cinnamon"
        " Eval s Main.runState | grep -F '[true,\"2\"]'"
    )


class Xfce(X11):
    ANSWERS = "wmctrl -lx | grep -F xfce4-panel"


class Cosmic(Desktop):
    """COSMIC tells another program which windows are open, and lets only its own protocol know more or steer them."""

    ANSWERS = Desktop.TRAY_ANSWERS

    def windows(self) -> list[Window]:
        return [
            Window(
                window["app-id"],
                window["title"],
                False,
                (0, 0, 0, 0),
                window["identifier"],
            )
            for window in self._json("lswt --json")["toplevels"]
        ]

    def _drawn(self, window: Window) -> bool:
        return True

    def active(self) -> Window | None:
        raise NotImplementedError("COSMIC does not tell which window has the focus")

    def wait_until_active(self, app: str, timeout: float = 60) -> None:
        self.active()

    def activate(self, app: str) -> None:
        raise NotImplementedError("COSMIC lets no other program move the focus")

    def close(self, app: str) -> None:
        raise NotImplementedError("COSMIC lets no other program close a window")


DESKTOPS: dict[str, type[Desktop]] = {
    "cinnamon": Cinnamon,
    "cosmic": Cosmic,
    "gnome": Gnome,
    "plasma": Plasma,
    "sway": Sway,
    "xfce": Xfce,
}


def session(machine: QemuMachine, desktop: str, user: str, uid: int) -> Desktop:
    """The user's session on this desktop, once it answers."""
    found = DESKTOPS[desktop](machine, user, uid)
    found.ready()
    return found
