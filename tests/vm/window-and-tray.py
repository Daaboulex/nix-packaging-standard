import gi

gi.require_version("Gtk", "3.0")
gi.require_version("AyatanaAppIndicator3", "0.1")

from gi.repository import AyatanaAppIndicator3, GLib, Gtk  # noqa: E402

GLib.set_prgname("std probe")

item = AyatanaAppIndicator3.Indicator.new(
    "std-probe-item",
    "dialog-information",
    AyatanaAppIndicator3.IndicatorCategory.APPLICATION_STATUS,
)
item.set_status(AyatanaAppIndicator3.IndicatorStatus.ACTIVE)
menu = Gtk.Menu()
menu.show_all()
item.set_menu(menu)

window = Gtk.Window(title="Std probe")
window.set_default_size(320, 200)
window.connect("destroy", Gtk.main_quit)
window.show_all()

Gtk.main()
