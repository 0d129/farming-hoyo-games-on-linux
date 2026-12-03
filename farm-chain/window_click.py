#!/usr/bin/env python3
"""Click inside a window, at a point given relative to its top-left corner, with a real X11 click (XTest).
The window (matched by WM_CLASS, or by title with name=<title>) is raised first and must not be covered where the click lands.

  window_click.py <window> <x> <y> [<w> <h>]   click at (x, y) inside the window; with <w> <h>, x and y
                                               are for a window that size and get scaled to the real one
  window_click.py <window> geometry            print "x y width height" of the window
  window_click.py idle                         print how long (ms) the user hasn't touched mouse/keyboard
<window> is a WM_CLASS, or name=<title>. Used by updates.sh for launcher buttons that have no
command-line equivalent."""
import ctypes
import ctypes.util
import os
import subprocess
import sys
import time

if len(sys.argv) not in (2, 3, 4, 6) or (len(sys.argv) == 2 and sys.argv[1] != 'idle'):
    sys.exit(__doc__)
WM_CLASS = sys.argv[1]
RAISE = os.path.join(os.path.dirname(os.path.realpath(__file__)), '..', 'zzz-onedragon', 'raise_game.py')

x = ctypes.cdll.LoadLibrary(ctypes.util.find_library('X11'))
xtst = ctypes.cdll.LoadLibrary(ctypes.util.find_library('Xtst'))
x.XOpenDisplay.restype = ctypes.c_void_p
x.XDefaultRootWindow.restype = ctypes.c_ulong
x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x.XFlush.argtypes = [ctypes.c_void_p]
x.XTranslateCoordinates.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
                                    ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                                    ctypes.POINTER(ctypes.c_ulong)]
x.XGetGeometry.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong)] + \
    [ctypes.POINTER(ctypes.c_int)] * 2 + [ctypes.POINTER(ctypes.c_uint)] * 4
xtst.XTestFakeMotionEvent.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_ulong]
xtst.XTestFakeButtonEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]

dpy = x.XOpenDisplay(None)
if not dpy:
    sys.exit('cannot open X display')
root = x.XDefaultRootWindow(dpy)

if sys.argv[1] == 'idle':
    class XScreenSaverInfo(ctypes.Structure):
        _fields_ = [('window', ctypes.c_ulong), ('state', ctypes.c_int), ('kind', ctypes.c_int),
                    ('til_or_since', ctypes.c_ulong), ('idle', ctypes.c_ulong), ('eventMask', ctypes.c_ulong)]
    xss = ctypes.cdll.LoadLibrary(ctypes.util.find_library('Xss'))
    xss.XScreenSaverAllocInfo.restype = ctypes.POINTER(XScreenSaverInfo)
    xss.XScreenSaverQueryInfo.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(XScreenSaverInfo)]
    info = xss.XScreenSaverAllocInfo()
    xss.XScreenSaverQueryInfo(dpy, root, info)
    print(info.contents.idle)
    sys.exit(0)

# raise_game.py finds the window by WM_CLASS, raises it and prints its id
out = subprocess.run([sys.executable, RAISE, WM_CLASS], capture_output=True, text=True)
if out.returncode != 0:
    sys.exit(out.stderr.strip() or f'window {WM_CLASS} not found')
win = int(out.stdout.split()[-1], 16)
time.sleep(0.5)

ax, ay, child = ctypes.c_int(), ctypes.c_int(), ctypes.c_ulong()
x.XTranslateCoordinates(dpy, win, root, 0, 0, ctypes.byref(ax), ctypes.byref(ay), ctypes.byref(child))
r, gx, gy = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_int()
w, h, bw, depth = ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint()
x.XGetGeometry(dpy, win, ctypes.byref(r), ctypes.byref(gx), ctypes.byref(gy),
               ctypes.byref(w), ctypes.byref(h), ctypes.byref(bw), ctypes.byref(depth))

if sys.argv[2] == 'geometry':
    print(ax.value, ay.value, w.value, h.value)
    sys.exit(0)

cx, cy = int(sys.argv[2]), int(sys.argv[3])
if len(sys.argv) == 6:  # coordinates measured on a window of another size (e.g. other DPI scaling)
    cx, cy = cx * w.value // int(sys.argv[4]), cy * h.value // int(sys.argv[5])
px, py = ax.value + cx, ay.value + cy
for dx in (-5, 0):  # move in, so the page sees a hover before the click
    xtst.XTestFakeMotionEvent(dpy, -1, px + dx, py, 0); x.XFlush(dpy); time.sleep(0.1)
xtst.XTestFakeButtonEvent(dpy, 1, 1, 0); x.XFlush(dpy); time.sleep(0.08)
xtst.XTestFakeButtonEvent(dpy, 1, 0, 0); x.XFlush(dpy)
print(f'clicked {px},{py} in window 0x{win:x}')
