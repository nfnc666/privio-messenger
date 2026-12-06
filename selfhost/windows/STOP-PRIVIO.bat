@echo off
setlocal
title PRIVIO - Stopp
call "%~dp0_common.bat" || (pause & exit /b 1)
echo  PRIVIO wird angehalten. Nachrichten warten so lange bei den Absendern.
rem Ueber das Dashboard, damit es sich merkt, dass der Server aus bleiben soll.
curl -s -f -o nul -X POST -H "x-privio-manager: 1" -H "content-type: application/json" -H "origin: %DASHBOARD%" -d "{}" "%DASHBOARD%/api/server/stop" 2>nul
if errorlevel 1 %COMPOSE% stop server db
timeout /t 15 /nobreak >nul
%COMPOSE% stop server db tunnel tunnel-quick >nul 2>nul
echo  Angehalten. Das Dashboard bleibt erreichbar: %DASHBOARD%
timeout /t 4 /nobreak >nul
