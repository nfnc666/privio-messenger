@echo off
setlocal
title PRIVIO - Backup
call "%~dp0_common.bat" || (pause & exit /b 1)
echo  Verschluesseltes Backup wird erstellt ...
%COMPOSE% exec -T manager node src/cli.mjs backup
if errorlevel 1 (echo  [FEHLER] Backup fehlgeschlagen. & pause & exit /b 1)
echo.
echo  Gespeichert in: %PRIVIO_DIR%\backups
pause
