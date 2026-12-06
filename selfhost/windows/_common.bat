@echo off
rem Gemeinsame Vorbereitung fuer alle PRIVIO-Skripte. Wird von den anderen
rem Dateien aufgerufen, nicht direkt.
chcp 65001 >nul
set "PRIVIO_DIR=%~dp0.."
pushd "%PRIVIO_DIR%" || exit /b 1
set "PRIVIO_DIR=%CD%"
popd
set "COMPOSE=docker compose --project-directory "%PRIVIO_DIR%" -f "%PRIVIO_DIR%\docker-compose.yml""
set "MANAGER_PORT=8787"
if exist "%PRIVIO_DIR%\.env" (
  for /f "usebackq tokens=1,* delims==" %%a in ("%PRIVIO_DIR%\.env") do (
    if "%%a"=="MANAGER_PORT" set "MANAGER_PORT=%%b"
  )
)
set "DASHBOARD=http://127.0.0.1:%MANAGER_PORT%"

where docker >nul 2>nul
if errorlevel 1 (
  echo.
  echo  [FEHLER] Docker ist nicht installiert.
  echo  Installiere Docker Desktop: https://www.docker.com/products/docker-desktop/
  echo  Waehle bei der Installation "Use WSL 2", starte den PC neu und fuehre
  echo  dieses Skript dann noch einmal aus.
  exit /b 1
)

docker info >nul 2>nul
if not errorlevel 1 goto :docker_ready
echo  Docker Desktop wird gestartet ...
if exist "%ProgramFiles%\Docker\Docker\Docker Desktop.exe" start "" "%ProgramFiles%\Docker\Docker\Docker Desktop.exe"
for /l %%i in (1,1,60) do (
  timeout /t 3 /nobreak >nul
  docker info >nul 2>nul && goto :docker_ready
)
echo.
echo  [FEHLER] Docker Desktop antwortet nicht. Starte es von Hand und warte,
echo  bis unten links "Engine running" steht. Dann dieses Skript erneut starten.
exit /b 1

:docker_ready
for /f "delims=" %%o in ('docker info --format "{{.OSType}}"') do set "DOCKER_OS=%%o"
if /i not "%DOCKER_OS%"=="linux" (
  echo  [FEHLER] Docker laeuft im Windows-Container-Modus. Rechtsklick auf das
  echo  Docker-Symbol in der Taskleiste: "Switch to Linux containers".
  exit /b 1
)
exit /b 0
