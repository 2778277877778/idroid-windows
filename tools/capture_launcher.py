#!/usr/bin/env python3
"""Launch the Windows launcher in remote mode, click Start, and PrintWindow-screenshot it."""
import ctypes, json, os, subprocess, sys, time
from ctypes import wintypes
from PIL import Image

ROOT = r"C:\deepseekharnessWORKPLACE\idroid-win"
DLL = os.path.join(ROOT, r"windows\iDroidWin\bin\Release\net10.0-windows\win-x64\iDroidWin.dll")
OUT = os.path.join(ROOT, r"runtime\vm\launcher-ios-logo.png")
DATA = os.path.join(ROOT, r"runtime\live-data")

os.makedirs(DATA, exist_ok=True)
with open(os.path.join(DATA, "config.json"), "w", encoding="utf-8") as f:
    json.dump({"RuntimeMode": "remote", "RemoteHost": "127.0.0.1", "PanelPort": 27042,
               "Rotation": 0, "ScaleMode": "fit", "ShowFps": True, "VmMemoryMb": 8192,
               "Cpus": 4, "RefreshHz": 60, "WslDistro": "iDroid", "DataDir": DATA}, f)

env = dict(os.environ)
env["IDROIDWIN_DATA"] = DATA
p = subprocess.Popen(["dotnet", DLL], env=env)
time.sleep(8)

u = ctypes.windll.user32
g = ctypes.windll.gdi32
EnumProc = ctypes.WINFUNCTYPE(ctypes.c_bool, wintypes.HWND, wintypes.LPARAM)
hwnds = []

@EnumProc
def find_cb(h, l):
    pid = wintypes.DWORD()
    u.GetWindowThreadProcessId(h, ctypes.byref(pid))
    if pid.value == p.pid:
        n = u.GetWindowTextLengthW(h)
        b = ctypes.create_unicode_buffer(n + 2)
        u.GetWindowTextW(h, b, n + 2)
        if b.value == "iDroid for Windows":
            hwnds.append(h)
    return True

u.EnumWindows(find_cb, 0)
if not hwnds:
    print("window not found")
    p.terminate()
    sys.exit(1)
hwnd = hwnds[0]

# Click Start.
EnumChildWindows = u.EnumChildWindows
SendMessageW = u.SendMessageW

def text(h):
    n = u.GetWindowTextLengthW(h)
    b = ctypes.create_unicode_buffer(n + 2)
    u.GetWindowTextW(h, b, n + 2)
    return b.value

found = []

@EnumProc
def cb(h, l):
    if text(h) == "Start":
        found.append(h)
    return True

EnumChildWindows(hwnd, cb, 0)
if found:
    SendMessageW(found[0], 0x00F5, 0, 0)  # BM_CLICK
    print("clicked Start")
else:
    print("Start button not found")

u.ShowWindow(hwnd, 9)
u.SetForegroundWindow(hwnd)
time.sleep(12)

# PrintWindow into a DIB; ImageGrab on a DPI-scaled window can return black.
rect = wintypes.RECT()
u.GetWindowRect(hwnd, ctypes.byref(rect))
w, h = rect.right - rect.left, rect.bottom - rect.top
hdc = u.GetWindowDC(hwnd)
mdc = g.CreateCompatibleDC(hdc)
bmp = g.CreateCompatibleBitmap(hdc, w, h)
g.SelectObject(mdc, bmp)
if not u.PrintWindow(hwnd, mdc, 2):  # PW_RENDERFULLCONTENT
    print("PrintWindow failed")

class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wintypes.DWORD), ("biWidth", wintypes.LONG), ("biHeight", wintypes.LONG),
                ("biPlanes", wintypes.WORD), ("biBitCount", wintypes.WORD),
                ("biCompression", wintypes.DWORD), ("biSizeImage", wintypes.DWORD),
                ("biXPelsPerMeter", wintypes.LONG), ("biYPelsPerMeter", wintypes.LONG),
                ("biClrUsed", wintypes.DWORD), ("biClrImportant", wintypes.DWORD)]

class BITMAPINFO(ctypes.Structure):
    _fields_ = [("bmiHeader", BITMAPINFOHEADER), ("bmiColors", wintypes.DWORD * 3)]

bi = BITMAPINFO()
bi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
bi.bmiHeader.biWidth = w
bi.bmiHeader.biHeight = -h
bi.bmiHeader.biPlanes = 1
bi.bmiHeader.biBitCount = 32
bi.bmiHeader.biCompression = 0
buf = ctypes.create_string_buffer(w * h * 4)
g.GetDIBits(mdc, bmp, 0, h, buf, ctypes.byref(bi), 0)
img = Image.frombuffer("RGB", (w, h), buf, "raw", "BGRX", 0, 1)
img.save(OUT)
print("saved", OUT, img.size, "nonzero", sum(1 for v in img.getdata() if v != (0, 0, 0)))
g.DeleteObject(bmp)
g.DeleteDC(mdc)
u.ReleaseDC(hwnd, hdc)
p.terminate()
try:
    p.wait(5)
except Exception:
    p.kill()
