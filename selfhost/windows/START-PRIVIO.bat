@echo off
setlocal
title PRIVIO - Start
call "%~dp0_common.bat" || (pause & exit /b 1)
if not exist "%PRIVIO_DIR%\.env" (echo  Zuerst INSTALL-PRIVIO.bat ausfuehren. & pause & exit /b 1)
echo  PRIVIO wird gestartet ...
%COMPOSE% up -d || (echo  [FEHLER] Start fehlgeschlagen. & pause & exit /b 1)
rem Dem Dashboard sagen, dass der Server laufen soll (hebt ein "Stoppen" auf).
curl -s -o nul -X POST -H "x-privio-manager: 1" -H "content-type: application/json" -H "origin: %DASHBOARD%" -d "{}" "%DASHBOARD%/api/server/start" 2>nul
echo  PRIVIO laeuft. Dashboard: %DASHBOARD%
timeout /t 4 /nobreak >nul
