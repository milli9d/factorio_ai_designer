@echo off
rem Starts the AI sidecar without a window (a clicked console window would freeze it), then Factorio with UDP enabled.
rem Steam launch options:  "C:\Users\YOUR_NAME\AppData\Roaming\Factorio\mods\factorio_ai_designer\launch.cmd" %%command%%
start "" pyw -3 "%~dp0sidecar\main.py" --with-game --log "%TEMP%\ai_designer_sidecar.log"
%* --enable-lua-udp=25100
