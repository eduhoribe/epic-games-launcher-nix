#!@python@
"""Decode a generated AVIF through the same WebKit stack as the launcher."""
import ctypes
import sys

POINTER = ctypes.c_void_p


def api(library, name, result, arguments):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = arguments
    return function


gtk = ctypes.CDLL("libgtk-3.so.0", mode=ctypes.RTLD_GLOBAL)
webkit = ctypes.CDLL("libwebkit2gtk-4.1.so.0", mode=ctypes.RTLD_GLOBAL)
gobject = ctypes.CDLL("libgobject-2.0.so.0")
glib = ctypes.CDLL("libglib-2.0.so.0")
api(gtk, "gtk_init", None, [POINTER, POINTER])(None, None)
window = api(gtk, "gtk_window_new", POINTER, [ctypes.c_int])(0)
view = api(webkit, "webkit_web_view_new", POINTER, [])()
api(gtk, "gtk_container_add", None, [POINTER, POINTER])(window, view)
api(gtk, "gtk_widget_show_all", None, [POINTER])(window)
get_title = api(webkit, "webkit_web_view_get_title", ctypes.c_char_p, [POINTER])
quit_loop = api(gtk, "gtk_main_quit", None, [])
passed = False


@ctypes.CFUNCTYPE(None, POINTER, POINTER, POINTER)
def title_changed(_object, _parameter, _data):
    global passed
    title = get_title(view)
    if title:
        print("AVIF decode:", title.decode(), flush=True)
        passed = title == b"loaded:2"
        quit_loop()


api(gobject, "g_signal_connect_data", ctypes.c_ulong,
    [POINTER, ctypes.c_char_p, POINTER, POINTER, POINTER, ctypes.c_int])(
        view, b"notify::title", title_changed, None, None, 0)


@ctypes.CFUNCTYPE(ctypes.c_int, POINTER)
def timed_out(_data):
    print("AVIF decode timed out", flush=True)
    quit_loop()
    return 0


api(glib, "g_timeout_add", ctypes.c_uint, [ctypes.c_uint, POINTER, POINTER])(
    10000, timed_out, None)
# A generated solid-red 2x2 AVIF; no network or store artwork required.
image = (
    "AAAAHGZ0eXBhdmlmAAAAAG1pZjFhdmlmbWlhZgAAANZtZXRhAAAAAAAAACFoZGxyAAAAAAAA"
    "AABwaWN0AAAAAAAAAAAAAAAAAAAAACJpbG9jAAAAAERAAAEAAQAAAAAA+gABAAAAAAAAACgAAAAj"
    "aWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABhdjAxAAAAAA5waXRtAAAAAAABAAAAVmlwcnAA"
    "AAA4aXBjbwAAAAxhdjFDgUBsAAAAABRpc3BlAAAAAAAAAAIAAAACAAAAEHBpeGkAAAAAAwwMDAAA"
    "ABZpcG1hAAAAAAAAAAEAAQOBAgMAAAAwbWRhdBIACghYADa0BDQbhDIaGUeHhiGJpppmgAAA"
    "kD+bDGFLK02PUUVOpCA="
)
html = (
    '<img onload="document.title=\'loaded:\'+this.naturalWidth" '
    'onerror="document.title=\'decode-failed\'" '
    f'src="data:image/avif;base64,{image}">'
)
api(webkit, "webkit_web_view_load_html", None,
    [POINTER, ctypes.c_char_p, ctypes.c_char_p])(view, html.encode(), b"http://localhost/")
api(gtk, "gtk_main", None, [])()
sys.exit(0 if passed else 1)
