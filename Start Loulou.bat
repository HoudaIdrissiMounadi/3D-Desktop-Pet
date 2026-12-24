@echo off
rem 3D Desktop Pet launcher: starts the Python backend (hidden) and the Godot desktop pet.
rem Godot is looked up in this order: GODOT environment variable, runtime\ in this folder,
rem then any Godot 4.x executable on PATH.
setlocal
set "HERE=%~dp0"
if defined GODOT if exist "%GODOT%" goto :found
for %%F in ("%HERE%runtime\Godot_v4*_win64.exe") do set "GODOT=%%~fF"
if defined GODOT if exist "%GODOT%" goto :found
for %%N in (godot.exe godot4.exe Godot_v4.8-stable_win64.exe) do (
  for /f "delims=" %%P in ('where %%N 2^>nul') do if not defined GODOT set "GODOT=%%P"
)
if defined GODOT if exist "%GODOT%" goto :found
echo Godot 4 was not found.
echo  - Put Godot_v4.x-stable_win64.exe in "%HERE%runtime\", or
echo  - set the GODOT environment variable to the full path of the Godot exe.
pause
exit /b 1
:found
rem backend (no console window); if one is already running it simply exits
start "" pyw -3 "%HERE%backend\pet_server.py"
rem pet window
start "" "%GODOT%" --path "%HERE%godot"
endlocal
