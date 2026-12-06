@echo off
setlocal
title PRIVIO - Daten von Render uebernehmen
call "%~dp0_common.bat" || (pause & exit /b 1)
echo.
echo  Kopiert die Datenbank des alten Render-Servers hierher.
echo  Die alte Datenbank wird dabei NUR GELESEN, dort wird nichts veraendert.
echo  Der jetzige Stand hier wird vorher verschluesselt gesichert.
echo.
echo  Die Adresse findest du im Render-Dashboard: Datenbank - Connect -
echo  "External Database URL" (beginnt mit postgresql://).
echo.
set /p "SOURCE_DATABASE_URL=  Adresse einfuegen und Enter: "
if "%SOURCE_DATABASE_URL%"=="" (echo  Abgebrochen. & pause & exit /b 1)
%COMPOSE% exec -T -e SOURCE_DATABASE_URL manager node src/cli.mjs import
set "SOURCE_DATABASE_URL="
pause
