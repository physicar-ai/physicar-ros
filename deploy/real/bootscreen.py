"""The cover of the rear screen while its page is not there: the logo with the moving intro, and after a minute the way
in (name, password, address), which stands nowhere else on the robot. It needs neither the browser nor the web server.
physicar.sh ("Rear screen") starts and ends it. The intro: static/img/intro/intro.json."""
import ctypes
import json
import os
import signal
import socket
import sys
import time
import tkinter

from PIL import Image, ImageDraw, ImageTk

SERVER = os.path.join(os.path.dirname(os.path.realpath(__file__)), '../../physicar_webserver')
IMG = os.path.join(SERVER, 'static/img')
HOTSPOT_DONE = '/run/physicar/hotspot-boot-done'
WAY_IN = 60, 180          # s: with the hotspot's set-up over, and at the latest
START = time.monotonic()
todo = {}                 # what comes next: when, with what. Not Tk's own timers: they stand still when the clock is set back


# The X server's own layer above all windows: nothing the browser opens flashes through it. The windows below draw into
# pictures of their own meanwhile: the page is there the moment the cover goes.
x11, composite = ctypes.CDLL('libX11.so.6'), ctypes.CDLL('libXcomposite.so.1')
x11.XOpenDisplay.restype = ctypes.c_void_p
display = ctypes.c_void_p(x11.XOpenDisplay(None) or sys.exit('no X server'))
screen = ctypes.c_ulong(x11.XDefaultRootWindow(display))
composite.XCompositeRedirectSubwindows(display, screen, 0)
layer = composite.XCompositeGetOverlayWindow(display, screen)
x11.XSync(display, 0)
go_on = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(lambda *_: 0)
x11.XSetErrorHandler(go_on)                                  # a refused request would end the program


def leave(*_):
    """The X server would fill the browser's window with its white ground before the page: it has none any more."""
    ids, n = ctypes.POINTER(ctypes.c_ulong)(), ctypes.c_uint()
    x11.XQueryTree(display, screen, *[ctypes.byref(ctypes.c_ulong()) for _ in range(2)], ctypes.byref(ids), ctypes.byref(n))
    for i in range(n.value):
        x11.XSetWindowBackgroundPixmap(display, ctypes.c_ulong(ids[i]), 0)
    x11.XSync(display, 0)
    os._exit(0)


signal.signal(signal.SIGTERM, leave)
tk = tkinter.Tk(use=str(layer))
tk.geometry('800x480+0+0')
canvas = tkinter.Canvas(tk, width=800, height=480, highlightthickness=0, cursor='none')
canvas.pack()
windows = [ctypes.c_ulong(w.winfo_id()) for w in (tk, canvas)]
tk.winfo_pointerxy()                                         # an answer from the X server: it has made them
for window in windows:                                       # no colour of their own before the first picture
    x11.XSetWindowBackgroundPixmap(display, window, 0)
x11.XSync(display, 0)
splash = Image.open(f'{IMG}/splash.png').convert('RGBA')
logo = ImageTk.PhotoImage(splash.convert('RGB'))
canvas.create_image(0, 0, image=logo, anchor='nw')


class Part:
    """One moving part of the intro, over its piece of the logo picture."""

    def __init__(self, file, x, y):
        self.film = Image.open(f'{IMG}/intro/{file}')
        self.back = splash.crop((x, y, x + self.film.width, y + self.film.height))
        self.item, self.pictures = canvas.create_image(x, y, anchor='nw'), []

    def show(self, i):
        if i == len(self.pictures):      # decoded while it plays for the first time: no long wait at the start
            self.film.seek(i)
            picture = Image.alpha_composite(self.back, self.film.convert('RGBA'))
            self.pictures.append(ImageTk.PhotoImage(picture.convert('RGB')))
        canvas.itemconfigure(self.item, image=self.pictures[i])


def play(i, due):
    for part in parts:
        part.show(i)
    due = max(due + 1 / intro['fps'], time.monotonic())      # late: slower, nothing is left out
    todo[play] = due, ((i + 1) % frames, due)


def way_in():
    """Network > Connect of the page (kiosk.html, kiosk.css), in its words and its look."""
    waited = time.monotonic() - START
    if waited < WAY_IN[0] or waited < WAY_IN[1] and not os.path.exists(HOTSPOT_DONE):
        todo[way_in] = time.monotonic() + 1, ()
        return
    sys.path.insert(0, SERVER)
    from physicar_webserver.auth import get_password
    name, password, dots = socket.gethostname(), get_password(), '•' * 8

    big = Image.new('RGBA', (4 * 800, 4 * 480))              # drawn four times as large: smooth corners
    draw = ImageDraw.Draw(big)
    for x, y, right, bottom, radius, fill, line in (
            (50, 14, 750, 346, 16, '#1a1a2e', '#48485c'), (74, 60, 395, 194, 12, '#26233f', '#483b6d'),
            (405, 60, 726, 194, 12, '#26233f', '#483b6d'), (74, 248, 726, 324, 12, '#26233f', '#483b6d')):
        draw.rounded_rectangle([4 * x, 4 * y, 4 * right, 4 * bottom], 4 * radius, fill, line, 4)
    draw.ellipse([4 * 690, 4 * 129, 4 * 712, 4 * 143], outline='#888888', width=7)                   # the eye
    draw.ellipse([4 * 696, 4 * 131, 4 * 706, 4 * 141], fill='#888888')
    way_in.panel = ImageTk.PhotoImage(Image.alpha_composite(splash, big.resize((800, 480), Image.LANCZOS))
                                      .crop((50, 14, 751, 347)).convert('RGB'))
    canvas.create_image(50, 14, image=way_in.panel, anchor='nw')

    def write(x, y, text, size, color, font='Noto Sans', **more):
        return canvas.create_text(x, y, text=text, font=(font, -size, 'bold'), fill=color, justify='center', **more)

    def value(x, text, width):
        return write(x, 136, text, 24 if len(text) <= 32 else 18, '#ffd54f', 'DejaVu Sans Mono', width=width)

    for y, step, title in (38, 'Step 1', 'Connect to WiFi'), (226, 'Step 2', 'Open in browser'):
        write(74, y, step, 17, '#ffd54f', anchor='w')
        write(136, y, title, 20, '#ffffff', anchor='w')
    write(234, 80, 'WIFI SSID', 14, '#aaaaaa')
    write(565, 80, 'WIFI PW', 14, '#aaaaaa')
    write(400, 286, 'https://real.physicar.ai', 29, '#ffd54f', 'DejaVu Sans Mono')
    value(234, name, 300)
    shown = [value(552, dots, 260)]

    def press(event):                                        # anywhere on the password's card
        if 405 < event.x < 726 and 60 < event.y < 194:
            text = canvas.itemcget(shown[0], 'text')
            canvas.delete(shown[0])
            shown[0] = value(552, password if text == dots else dots, 260)
    canvas.bind('<Button-1>', press)


way_in()
try:
    with open(f'{IMG}/intro/intro.json') as f:
        intro = json.load(f)
    parts = [Part(**part) for part in intro['parts']]
    frames = min(part.film.n_frames for part in parts)
    play(0, time.monotonic())
except (OSError, ValueError, KeyError, TypeError) as e:      # the logo stands still then
    print('intro:', e, file=sys.stderr)
while True:
    for do, (when, args) in list(todo.items()):
        if when <= time.monotonic():
            del todo[do]
            tk.after_idle(do, *args)
    tk.update()
    time.sleep(max(0.001, min([0.04] + [when - time.monotonic() for when, _ in todo.values()])))
