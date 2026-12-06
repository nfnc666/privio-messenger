@echo off
setlocal
title PRIVIO - Neustart
call "%~dp0_common.bat" || (pause & exit /b 1)
echo  PRIVIO wird neu gestartet ...
curl -s -f -o nul -X POST -H "x-privio-manager: 1" -H "content-type: application/json" -H "origin: %DASHBOARD%" -d "{}" "%DASHBOARD%/api/server/restart" 2>nul
if errorlevel 1 %COMPOSE% restart
echo  Fertig. Status im Dashboard: %DASHBOARD%
timeout /t 4 /nobreak >nul
