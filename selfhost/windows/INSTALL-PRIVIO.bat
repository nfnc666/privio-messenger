@echo off
setlocal
title PRIVIO - Installation
call "%~dp0_common.bat" || goto :fail
echo.
echo  ================================================
echo    PRIVIO Server - Einrichtung
echo  ================================================
echo.
echo  [1/6] Docker gefunden und bereit.

echo  [2/6] Programme werden gebaut. Beim ersten Mal dauert das 5-15 Minuten ...
%COMPOSE% build || (echo  [FEHLER] Der Bau ist fehlgeschlagen. Internetverbindung pruefen. & goto :fail)

echo  [3/6] Passwoerter und Schluessel werden erzeugt (nur beim ersten Mal) ...
docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs init /w || goto :fail

echo.
echo  [4/6] Wie soll PRIVIO von aussen erreichbar sein?
echo.
echo    1  Eigene Domain ueber Cloudflare Tunnel  (dauerhafte Adresse, empfohlen)
echo    2  Schnelltest ueber trycloudflare.com     (Adresse aendert sich bei jedem Start)
echo    3  Gar nicht, nur auf diesem PC
echo.
choice /c 123 /n /m "  Auswahl [1/2/3]: "
if errorlevel 3 goto :mode_none
if errorlevel 2 goto :mode_quick

echo.
echo  Den Tunnel-Token findest du in Cloudflare Zero Trust unter
echo  Networks - Tunnels - dein Tunnel - Install connector (die lange Zeichenkette
echo  nach "--token"). Anleitung: SELF-HOSTING.md, Abschnitt 3.
echo.
set /p "VALUE=  Tunnel-Token einfuegen (Rechtsklick) und Enter: "
if "%VALUE%"=="" (echo  Kein Token eingegeben. & goto :fail)
docker run --rm -e VALUE -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs set /w CLOUDFLARE_TUNNEL_TOKEN >nul || goto :fail
set "VALUE="
set /p "PUBLIC=  Deine Adresse, z.B. https://api.deine-domain.ch : "
echo %PUBLIC% | findstr /b /c:"https://" >nul || (echo  Die Adresse muss mit https:// beginnen. & goto :fail)
docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs set /w PUBLIC_URL %PUBLIC% >nul || goto :fail
docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs set /w COMPOSE_PROFILES named >nul || goto :fail
goto :mode_done
:mode_quick
docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs set /w COMPOSE_PROFILES quick >nul || goto :fail
goto :mode_done
:mode_none
docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs set /w COMPOSE_PROFILES none >nul || goto :fail
:mode_done

echo  [5/6] PRIVIO wird gestartet ...
%COMPOSE% up -d || goto :fail

echo  [6/6] Automatischer Start nach Windows-Neustart wird eingerichtet ...
rem Docker Desktop beim Anmelden starten; die PRIVIO-Container starten dann
rem von selbst (restart: unless-stopped).
powershell -NoProfile -Command "$s=(New-Object -ComObject WScript.Shell).CreateShortcut([Environment]::GetFolderPath('Startup')+'\Docker Desktop.lnk'); $s.TargetPath=$env:ProgramFiles+'\Docker\Docker\Docker Desktop.exe'; $s.Save()" >nul 2>nul

echo.
echo  ================================================
echo    Fertig. Das Dashboard oeffnet sich jetzt:
echo    %DASHBOARD%
echo  ================================================
echo.
echo  WICHTIG: Kopiere diese zwei Dateien an einen sicheren Ort ausserhalb
echo  dieses PCs (z.B. USB-Stick). Ohne sie ist kein Backup wiederherstellbar:
echo    %PRIVIO_DIR%\.env
echo    %PRIVIO_DIR%\secrets\backup-key.txt
echo.
timeout /t 8 /nobreak >nul
start "" "%DASHBOARD%"
pause
exit /b 0

:fail
echo.
echo  Die Einrichtung wurde abgebrochen. Hilfe: SELF-HOSTING.md, "Fehlerbehebung".
pause
exit /b 1
