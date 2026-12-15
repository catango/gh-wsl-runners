@echo off
setlocal EnableExtensions
rem gh-runners.cmd - creates, provisions and deploys the "gh-runners" WSL2 distro (the runner host).
rem Thin wrapper around wsl.exe: the Linux-side logic is in host\bootstrap-distro.sh.
rem Nothing here runs anything on Windows except wsl.exe. No PowerShell.
rem NOTE: this file must keep CRLF line endings (see .gitattributes).
rem NOTE: wsl.exe calls that need no input use <nul so they cannot swallow console input.
rem Test wsl.exe exit codes with "neq 0": it returns negative codes that "errorlevel 1" misses.
rem NOTE: SHIFT also moves %0, so HERE is taken before any shift.

set "DISTRO=gh-runners"
set "ADMIN=runneradmin"
rem Name from "wsl --list --online". Override with the GH_RUNNERS_IMAGE environment variable.
if not defined GH_RUNNERS_IMAGE set "GH_RUNNERS_IMAGE=Ubuntu-26.04"
rem Folder of this file, with a trailing backslash.
set "HERE=%~dp0"
set "PROMPTED="
set "REPO_URL="
set "ENV_FILE="
set "KEY_FILE="
set "WANT_ENV="
set "WANT_KEY="
set "NO_PASSWORD="
set "NO_DEPLOY="
set "CMD=%~1"
if not "%CMD%"=="" shift

:parse
if "%~1"=="" goto :parsed
set "ARG=%~1"
if /i "%ARG%"=="--env" goto :opt_env
if /i "%ARG%"=="--key" goto :opt_key
if /i "%ARG%"=="--no-password" goto :opt_nopassword
if /i "%ARG%"=="--no-deploy" goto :opt_nodeploy
if "%ARG:~0,2%"=="--" goto :opt_unknown
if not defined REPO_URL set "REPO_URL=%ARG%"
shift
goto :parse

:opt_env
set "WANT_ENV=1"
set "ENV_FILE=%~2"
shift
shift
goto :parse

:opt_key
set "WANT_KEY=1"
set "KEY_FILE=%~2"
shift
shift
goto :parse

:opt_nopassword
set "NO_PASSWORD=1"
shift
goto :parse

:opt_nodeploy
set "NO_DEPLOY=1"
shift
goto :parse

:opt_unknown
echo.
echo Unknown option "%ARG%".
call :usage
set "RC=2"
goto :done

:parsed
if not defined REPO_URL set "REPO_URL=%GH_RUNNERS_REPO_URL%"

if not "%CMD%"=="" goto :dispatch

rem No argument: probably double-clicked. Ask, and keep the window open at the end.
set "PROMPTED=1"
echo.
echo  gh-runners - WSL2 runner host
echo.
echo    setup    create the "%DISTRO%" distro, provision it and install the runner stack
echo    shell    open a shell in the distro
echo    status   show distro and runner state
echo.
set /p "CMD=Subcommand: "

:dispatch
if /i "%CMD%"=="setup" goto :run_setup
if /i "%CMD%"=="shell" goto :run_shell
if /i "%CMD%"=="status" goto :run_status
if /i "%CMD%"=="help" goto :run_help
echo.
echo Unknown subcommand "%CMD%".
call :usage
set "RC=2"
goto :done

:run_help
call :usage
set "RC=0"
goto :done

:usage
echo.
echo Usage:
echo   gh-runners setup [repo-url] [--env FILE] [--key FILE] [--no-password] [--no-deploy]
echo   gh-runners shell
echo   gh-runners status
echo.
echo   repo-url         https URL of the public repository to clone ^(or set GH_RUNNERS_REPO_URL^)
echo   --env FILE       your filled-in runners.env ^(from config\runners.env.example^)
echo   --key FILE       the GitHub App private key ^(.pem^); installed root-only, never shown
echo   --no-password    do not ask for the password of %ADMIN% ^(not needed by setup itself^)
echo   --no-deploy      stop after creating and provisioning the distro
echo Running setup again is safe: it updates the checkout and runs install.sh again.
exit /b 0

:run_setup
call :setup
set "RC=%errorlevel%"
goto :done

:run_shell
call :need_distro
if %errorlevel% neq 0 (
  set "RC=1"
  goto :done
)
wsl.exe -d %DISTRO% --cd ~
set "RC=%errorlevel%"
goto :done

:run_status
echo Distros:
wsl.exe -l -v
call :distro_exists
if %errorlevel% neq 0 (
  echo.
  echo Distro "%DISTRO%" does not exist. Run: gh-runners setup
  set "RC=1"
  goto :done
)
echo.
wsl.exe -d %DISTRO% --exec sh -c ". /etc/os-release; echo os: $PRETTY_NAME; echo user: $(id -un); echo systemd: $(systemctl is-system-running); ls -d ~/gh-wsl-runners; for u in runners-netns docker runners-mirror runners-prune.timer; do echo $u: $(systemctl is-active $u); done; systemctl list-units 'gh-runner@*' --no-legend --plain | awk '{print $1, $3, $4}'"
set "RC=0"
goto :done

:done
if defined PROMPTED (
  echo.
  pause
)
exit /b %RC%


rem ------------------------------------------------------------------ setup
:setup
call :check_inputs
if %errorlevel% neq 0 exit /b 1

call :distro_exists
if %errorlevel% equ 0 goto :setup_provision

echo Installing %GH_RUNNERS_IMAGE% as "%DISTRO%" ...
wsl.exe --install %GH_RUNNERS_IMAGE% --name %DISTRO% --no-launch
if %errorlevel% neq 0 goto :setup_install_failed
call :distro_exists
if %errorlevel% neq 0 goto :setup_install_failed
goto :setup_provision

:setup_install_failed
echo.
echo ERROR: could not install or start the "%DISTRO%" distro.
echo        Check the image name with: wsl --list --online   ^(then set GH_RUNNERS_IMAGE^)
echo        Old WSL versions do not support --name: run  wsl --update
echo        Fallback: import an image by hand, see docs\windows-host-setup.md
exit /b 1

:setup_provision
if defined REPO_URL goto :setup_push
echo.
echo Repository URL to clone into the distro ^(https://..., public repository^).
set /p "REPO_URL=URL, or Enter to skip: "

:setup_push
echo.
echo Provisioning "%DISTRO%" ...
call :push_bootstrap
if %errorlevel% neq 0 goto :setup_failed
wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh provision "%REPO_URL%" <nul
if %errorlevel% neq 0 goto :setup_failed

if defined NO_PASSWORD goto :setup_restart
rem Exit 0 means the admin user has no password yet. passwd prompts on this console.
wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh needs-password <nul
if %errorlevel% neq 0 goto :setup_restart
echo.
echo Set the password for %ADMIN% ^(used by sudo in a shell; setup itself does not need it^):
wsl.exe -d %DISTRO% -u root -- passwd %ADMIN%
if %errorlevel% neq 0 goto :setup_failed

:setup_restart
if defined NO_DEPLOY wsl.exe -d %DISTRO% -u root --exec rm -f /tmp/gh-runners-bootstrap.sh <nul
rem wsl.conf (systemd, default user) only applies after a restart of this distro.
wsl.exe --terminate %DISTRO% <nul
if defined NO_DEPLOY goto :setup_end

echo.
echo Starting "%DISTRO%" with systemd ...
call :push_bootstrap
if %errorlevel% neq 0 goto :setup_failed
wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh wait-systemd 180 <nul
if %errorlevel% neq 0 goto :setup_failed

if not defined ENV_FILE goto :setup_key
echo Installing runners.env ...
type "%ENV_FILE%" | wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh install-env
if %errorlevel% neq 0 goto :setup_failed

:setup_key
if not defined KEY_FILE goto :setup_deploy
echo Installing the GitHub App key ...
type "%KEY_FILE%" | wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh install-key
if %errorlevel% neq 0 goto :setup_failed

:setup_deploy
echo.
echo Deploying: git pull, install.sh and the checks. The first run installs Docker and takes a few minutes.
wsl.exe -d %DISTRO% -u root --exec bash /tmp/gh-runners-bootstrap.sh deploy <nul
set "DEPLOY_RC=%errorlevel%"
wsl.exe -d %DISTRO% -u root --exec rm -f /tmp/gh-runners-bootstrap.sh <nul
if %DEPLOY_RC% equ 0 goto :setup_end
if %DEPLOY_RC% equ 3 goto :setup_checks_failed
goto :setup_failed

:setup_checks_failed
echo.
echo install.sh finished, but a check reported failures ^(see the output above^).
echo Fix the cause, then run "gh-runners setup" again.
exit /b 3

:setup_end
echo.
echo Done. You do not need to open a shell in "%DISTRO%".
if defined NO_DEPLOY echo   The runner stack is NOT installed yet: run "gh-runners setup" with --env and --key, or deploy by hand.
if not defined NO_DEPLOY if not defined ENV_FILE echo   No --env file this time: an existing /etc/gh-runners/runners.env is kept; without one the slots stay disabled.
echo   Windows side, still manual ^(docs\windows-host-setup.md^): the %%UserProfile%%\.wslconfig limits ^(step 1^)
echo   and keeping the distro running ^(step 3^).
if not exist "%UserProfile%\.wslconfig" echo   WARNING: %%UserProfile%%\.wslconfig does not exist: the VM may use more memory than you want.
if defined KEY_FILE echo   Delete the App key file on this machine now: "%KEY_FILE%"
echo   See the state with: gh-runners status
exit /b 0

:setup_failed
echo.
echo ERROR: setup failed ^(see the message above^). Running "gh-runners setup" again is safe.
wsl.exe -d %DISTRO% -u root --exec rm -f /tmp/gh-runners-bootstrap.sh <nul >nul 2>&1
exit /b 1


rem ----------------------------------------------------------------- helpers
:check_inputs
if defined WANT_ENV if not defined ENV_FILE (
  echo ERROR: --env needs a file name.
  exit /b 1
)
if defined WANT_KEY if not defined KEY_FILE (
  echo ERROR: --key needs a file name.
  exit /b 1
)
if not defined ENV_FILE goto :check_key
if not exist "%ENV_FILE%" (
  echo ERROR: runners.env file not found: "%ENV_FILE%"
  exit /b 1
)
for %%I in ("%ENV_FILE%") do set "ENV_FILE=%%~fI"
:check_key
if not defined KEY_FILE exit /b 0
if not exist "%KEY_FILE%" (
  echo ERROR: key file not found: "%KEY_FILE%"
  exit /b 1
)
for %%I in ("%KEY_FILE%") do set "KEY_FILE=%%~fI"
exit /b 0

:push_bootstrap
type "%HERE%host\bootstrap-distro.sh" | wsl.exe -d %DISTRO% -u root --exec tee /tmp/gh-runners-bootstrap.sh >nul
exit /b %errorlevel%

:distro_exists
wsl.exe -d %DISTRO% -u root --exec /bin/true <nul >nul 2>&1
exit /b %errorlevel%

:need_distro
call :distro_exists
if %errorlevel% neq 0 (
  echo Distro "%DISTRO%" does not exist. Run: gh-runners setup
  exit /b 1
)
exit /b 0
