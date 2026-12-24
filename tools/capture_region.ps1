param([string]$Out, [string]$Title = "Moss Pet", [int]$Pad = 0)
# Captures only the Moss Pet window area (DPI-aware), including layered/composited windows.
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class PetCap {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
  [DllImport("gdi32.dll")] public static extern bool BitBlt(IntPtr d, int x, int y, int w, int h, IntPtr s, int sx, int sy, int op);
  public struct RECT { public int L, T, R, B; }
  public static RECT Find(string prefix) {
    RECT found = new RECT();
    EnumWindows((h, l) => { var sb = new StringBuilder(256); GetWindowText(h, sb, 256);
      string t = sb.ToString();
      if (IsWindowVisible(h) && t.StartsWith(prefix) && !t.StartsWith(prefix + " -")) { GetWindowRect(h, out found); return false; }
      return true; }, IntPtr.Zero);
    return found;
  }
}
"@
[PetCap]::SetProcessDPIAware() | Out-Null
$r = [PetCap]::Find($Title)
$W = $r.R - $r.L + 2 * $Pad; $H = $r.B - $r.T + 2 * $Pad
if ($W -le 0) { Write-Error "pet window not found"; exit 1 }
$bmp = New-Object System.Drawing.Bitmap $W, $H
$g = [System.Drawing.Graphics]::FromImage($bmp)
$hdc = $g.GetHdc(); $src = [PetCap]::GetDC([IntPtr]::Zero)
[PetCap]::BitBlt($hdc, 0, 0, $W, $H, $src, $r.L - $Pad, $r.T - $Pad, 0x00CC0020 -bor 0x40000000) | Out-Null
[PetCap]::ReleaseDC([IntPtr]::Zero, $src) | Out-Null; $g.ReleaseHdc($hdc)
$bmp.Save($Out)
