@echo off
setlocal
title PRIVIO - Anrufe einrichten
call "%~dp0_common.bat" || goto :fail
echo.
echo  ================================================
echo    PRIVIO - Anrufe einrichten (eigener TURN-Server)
echo  ================================================
echo.
echo  Damit Anrufe zwischen zwei Handys in verschiedenen Netzen klappen,
echo  braucht PRIVIO einen eigenen TURN-Server. Er laeuft auf diesem PC.
echo.
echo  Vorher am Router freigeben (Portweiterleitung auf diesen PC):
echo     UDP 3478,  TCP 3478,  UDP 49160 bis 49200
echo  Wie das geht: SELF-HOSTING.md, Abschnitt "Anrufe".
echo.
echo  Jetzt brauche ich die oeffentliche IPv4-Adresse deines Internet-
echo  Anschlusses. Sie steht in der Router-Oberflaeche (bei der FRITZ!Box:
echo  Uebersicht, "Internet"). Nicht die Adresse des PCs (192.168...).
echo.
set "PUBLIC_IP="
set /p "PUBLIC_IP=  Oeffentliche IPv4-Adresse: "
if "%PUBLIC_IP%"=="" goto :fail

docker run --rm -v "%PRIVIO_DIR%:/w" privio-manager:local node src/cli.mjs turn /w %PUBLIC_IP% || goto :fail

echo.
echo  TURN-Server und Server werden (neu) gestartet ...
%COMPOSE% up -d turn server || goto :fail
echo.
echo  Fertig. Die App holt sich die neuen Einstellungen beim naechsten Start.
echo  Aendert dein Anbieter die IP-Adresse, dieses Skript einfach erneut
echo  ausfuehren: der Schluessel bleibt, nur die Adresse wird ersetzt.
echo.
pause
exit /b 0

:fail
echo.
echo  [FEHLER] Anrufe wurden nicht eingerichtet. Siehe Meldung oben.
pause
exit /b 1
