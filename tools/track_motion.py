"""Test helper: follows Loulou's window on screen (position only, no screenshots) and samples
CPU/RAM of the pet + backend. Usage: track_motion.py SECONDS OUT.csv [PID]"""
import ctypes, ctypes.wintypes as wt, csv, subprocess, sys, time
u = ctypes.windll.user32
secs, out = float(sys.argv[1]), sys.argv[2]
PID = int(sys.argv[3]) if len(sys.argv) > 3 else 0
def find():
    res = []
    @ctypes.WINFUNCTYPE(ctypes.c_bool, wt.HWND, wt.LPARAM)
    def cb(h, _):
        n = ctypes.create_unicode_buffer(64); u.GetWindowTextW(h, n, 64)
        pid = wt.DWORD(); u.GetWindowThreadProcessId(h, ctypes.byref(pid))
        if n.value.startswith("Loulou") and "-" not in n.value and u.IsWindowVisible(h) and (not PID or pid.value == PID): res.append(h)
        return True
    u.EnumWindows(cb, 0)
    return res[0] if res else None
def procs():
    o = subprocess.run(["powershell", "-NoProfile", "-Command",
        f"Get-Process -Id {PID} -ErrorAction SilentlyContinue | ForEach-Object {{ 'Godot_v4.8-stable_win64 {{0}} {{1}}' -f $_.CPU,$_.WorkingSet64 }}; Get-CimInstance Win32_Process | Where-Object {{ $_.Name -eq 'pythonw.exe' -and $_.CommandLine -like '*pet_server*' }} | ForEach-Object {{ $p = Get-Process -Id $_.ProcessId; 'pythonw {{0}} {{1}}' -f $p.CPU,$p.WorkingSet64 }}"],
        capture_output=True, text=True).stdout.split("\n")
    d = {}
    for line in o:
        p = line.split()
        if len(p) == 3: d[p[0]] = (float(p[1].replace(',', '.')), int(p[2]))
    return d
h = find(); assert h, "Loulou window not found"
sw, sh = u.GetSystemMetrics(0), u.GetSystemMetrics(1)
rows = []; t0 = time.time(); p0 = procs(); cpu_samples = []
last_p = p0; last_t = t0
while time.time() - t0 < secs:
    r = wt.RECT(); u.GetWindowRect(h, ctypes.byref(r))
    rows.append((round(time.time() - t0, 2), r.left, r.top))
    if len(rows) % 20 == 0:
        p = procs(); now = time.time()
        for k in p:
            if k in last_p:
                cpu_samples.append((k, (p[k][0] - last_p[k][0]) / (now - last_t) * 100 / 4, p[k][1] / 2**20))
        last_p, last_t = p, now
    time.sleep(0.25)
with open(out, "w", newline="") as f:
    csv.writer(f).writerows([("t", "x", "y")] + rows)
xs = [r[1] for r in rows]; ys = [r[2] for r in rows]
dirs = []; moving = False; stops = 0
for a, b in zip(rows, rows[1:]):
    dx = b[1] - a[1]
    if abs(dx) + abs(b[2] - a[2]) > 0:
        if not moving: moving = True
        if dx: d = 1 if dx > 0 else -1; dirs.append(d) if not dirs or dirs[-1] != d else None
    elif moving:
        moving = False; stops += 1
print(f"screen {sw}x{sh}; window 300x400")
print(f"x range {min(xs)}..{max(xs)}, y range {min(ys)}..{max(ys)}")
print(f"always fully on screen: {min(xs) >= 0 and min(ys) >= 0 and max(xs) + 300 <= sw and max(ys) + 400 <= sh}")
print(f"horizontal direction sequence (1=right,-1=left): {dirs}")
print(f"stops after moving: {stops}")
steps = [abs(b[1]-a[1]) + abs(b[2]-a[2]) for a, b in zip(rows, rows[1:]) if (b[1], b[2]) != (a[1], a[2])]
if steps: print(f"per 0.25 s step px: min {min(steps)} max {max(steps)} (smooth accel/decel if small values at ends)")
for k in ("Godot_v4.8-stable_win64", "pythonw"):
    c = [s[1] for s in cpu_samples if s[0] == k]; m = [s[2] for s in cpu_samples if s[0] == k]
    if c: print(f"{k}: CPU avg {sum(c)/len(c):.1f}% max {max(c):.1f}% (of all 4 threads), RAM {max(m):.0f} MB")
