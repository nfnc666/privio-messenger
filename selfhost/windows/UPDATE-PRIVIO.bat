@echo off
setlocal
title PRIVIO - Update
call "%~dp0_common.bat" || (pause & exit /b 1)
echo  [1/4] Backup vor dem Update ...
%COMPOSE% exec -T manager node src/cli.mjs backup
if errorlevel 1 (echo  [FEHLER] Ohne Backup wird nicht aktualisiert. & pause & exit /b 1)

echo  [2/4] Neuester Stand wird geholt ...
where git >nul 2>nul
if errorlevel 1 (
  echo  Git ist nicht installiert: https://git-scm.com/download/win
  echo  Ohne Git kann das Dashboard nur den Server selbst aktualisieren.
  pause & exit /b 1
)
git -C "%PRIVIO_DIR%\.." pull --ff-only
if errorlevel 1 (echo  [FEHLER] git pull fehlgeschlagen - lokale Aenderungen? & pause & exit /b 1)

echo  [3/4] Neu bauen ...
%COMPOSE% build || (echo  [FEHLER] Bau fehlgeschlagen, es laeuft weiter die alte Version. & pause & exit /b 1)

echo  [4/4] Neu starten ...
%COMPOSE% up -d || (pause & exit /b 1)
echo  Aktualisiert. Dashboard: %DASHBOARD%
pause
