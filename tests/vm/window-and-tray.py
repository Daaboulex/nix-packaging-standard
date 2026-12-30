import gi

gi.require_version("Gtk", "3.0")
gi.require_version("AyatanaAppIndicator3", "0.1")

from gi.repository import AyatanaAppIndicator3, Gdk, GLib, Gtk  # noqa: E402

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

style = Gtk.CssProvider()
style.load_from_data(b"#content { background: #ff00ff; }")
Gtk.StyleContext.add_provider_for_screen(
    Gdk.Screen.get_default(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
)

window = Gtk.Window(title="Std probe")
window.set_default_size(320, 200)
window.connect("destroy", Gtk.main_quit)
window.add(Gtk.EventBox(name="content"))
window.show_all()

Gtk.main()
