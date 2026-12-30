@echo off
rem Starts the AI sidecar without a window (a clicked console window would freeze it), then Factorio with UDP enabled.
rem Steam launch options:  cmd /c "%APPDATA%\Factorio\mods\factorio_ai_designer\launch.cmd" %command%
start "" pyw -3 "%~dp0sidecar\main.py" --with-game --log "%TEMP%\ai_designer_sidecar.log"
%* --enable-lua-udp=25100
