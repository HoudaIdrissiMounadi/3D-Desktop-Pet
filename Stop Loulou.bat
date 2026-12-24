@echo off
rem Stops the desktop pet window and its Python backend.
powershell -NoProfile -Command "try { Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8765/api/shutdown -Body '{}' -ContentType 'application/json' -TimeoutSec 3 | Out-Null } catch {}"
powershell -NoProfile -Command "Get-Process | Where-Object { $_.ProcessName -like 'Godot*' -and ($_.MainWindowTitle -like 'Loulou*' -or $_.MainWindowTitle -like 'Moss Pet*') } | Stop-Process -Force -ErrorAction SilentlyContinue"
echo Loulou stopped.
timeout /t 2 >nul
