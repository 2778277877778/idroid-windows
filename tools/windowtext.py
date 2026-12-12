import ctypes, subprocess, time, os, sys

exe = sys.argv[1]
env = dict(os.environ)
env["PATH"] = os.path.dirname(exe) + ";" + env["PATH"]
p = subprocess.Popen([exe, "--version"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
time.sleep(5)

user32 = ctypes.windll.user32
EnumWindows = user32.EnumWindows
EnumWindowsProc = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)
GetWindowThreadProcessId = user32.GetWindowThreadProcessId
GetWindowTextW = user32.GetWindowTextW
GetWindowTextLengthW = user32.GetWindowTextLengthW
EnumChildWindows = user32.EnumChildWindows

def text(h):
    n = GetWindowTextLengthW(h)
    buf = ctypes.create_unicode_buffer(n + 2)
    GetWindowTextW(h, buf, n + 2)
    return buf.value

found = []
@EnumWindowsProc
def cb(h, l):
    pid = ctypes.c_uint()
    GetWindowThreadProcessId(h, ctypes.byref(pid))
    if pid.value == p.pid:
        found.append(("TOP", text(h)))
        @EnumWindowsProc
        def cb2(c, l2):
            t = text(c)
            if t:
                found.append(("CHILD", t))
            return True
        EnumChildWindows(h, cb2, None)
    return True

EnumWindows(cb, None)
print("pid", p.pid, "exited", p.poll())
for kind, t in found:
    print(kind, repr(t))
p.kill()
