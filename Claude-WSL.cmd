@echo off
setlocal EnableExtensions
chcp 65001 >nul
rem A private Node.js downloaded on first use.
set "PATH=%PATH%;%~dp0runtime\node"
set "command=%~1"
if not defined command set "command=panel"

if /I "%command%"=="help" goto help
if /I "%command%"=="shell" goto shell
if /I "%command%"=="offline" goto offline
if /I "%command%"=="login" goto login
if /I "%command%"=="browser" goto browser
if /I "%command%"=="keyring" goto keyring
if /I "%command%"=="desktop" goto desktop
if /I "%command%"=="trial" goto trial
if /I "%command%"=="files" goto files
if /I "%command%"=="import-files" goto import_files
if /I "%command%"=="import-folder" goto import_folder
if /I "%command%"=="import-project" goto import_project
if /I "%command%"=="paste" goto paste
if /I "%command%"=="export" goto export
if /I "%command%"=="clean-imports" goto clean_imports
if /I "%command%"=="forward" goto forward
if /I "%command%"=="status" goto status
if /I "%command%"=="code" goto code
if /I "%command%"=="maintenance" goto maintenance
if /I "%command%"=="stop" goto stop
if /I "%command%"=="update" goto update
if /I "%command%"=="update-desktop" goto update_desktop

if /I "%command%"=="setup" goto setup
if /I "%command%"=="reinstall" goto reinstall
if /I "%command%"=="check" goto check
if /I "%command%"=="uninstall" goto uninstall
if /I "%command%"=="diagnose" goto diagnose
if /I "%command%"=="install-apps" goto install_apps
if /I "%command%"=="panel" goto panel

echo Unknown command: %command%
echo Run .\Claude-WSL help for available commands.
exit /b 2

:shell
call :launch_start Shell
set "result=%errorlevel%"
if not "%result%"=="0" echo To see or stop tasks that still run in tmux, without network: .\Claude-WSL offline
goto finished
:offline
call :launch_start Offline
goto finish
:login
call :launch_start Login
goto finish
:browser
call :launch_start Browser
goto finish
:keyring
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Keyring.ps1" -Configure
goto finish
:desktop
call :launch_run /usr/local/bin/claude-desktop
goto finish
:files
call :launch_run /usr/local/bin/claude-files
goto finish
:stop
call :launch_start Stop
goto finish
:status
call :launch_start Status
goto finish
:setup
:panel
rem The window has a process of its own, so this console closes at once.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Window.ps1" -Detach
goto finish
:reinstall
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Setup.ps1" -Reinstall
goto finish
:uninstall
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Setup.ps1" -Uninstall
goto finish
:check
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Setup.ps1" -CheckOnly
goto finish
:diagnose
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Diagnose.ps1"
goto finish
:install_apps
call :launch_start InstallApps
goto finish
:update_desktop
call :launch_start UpdateDesktop
goto finish
:update
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Start-WSL-Maintenance.ps1" -Mode UpdateApps
goto finish
:maintenance
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Start-WSL-Maintenance.ps1" -Mode Shell
goto finish
:trial
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0outputs\Start-Trial-Desktop.ps1"
exit /b 0
:import_files
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Import-to-WSL.ps1"
goto finish
:import_folder
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Import-to-WSL.ps1" -Folder
goto finish
:import_project
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Import-to-WSL.ps1" -Project
goto finish
:paste
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0outputs\Import-to-WSL.ps1" -Clipboard
goto finish
:export
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Manage-Projects.ps1" -Action Export -Name "%~2"
goto finish
:clean_imports
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Manage-Projects.ps1" -Action Clean
goto finish
:forward
node.exe "%~dp0outputs\Forward-Port.cjs" %2
goto finish
:code
rem Unquoted on purpose, so that quotes inside the arguments keep their meaning.
set CLAUDE_WSL_ARGS=%*
call :launch_start Claude
goto finish
:launch_start
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Start-Claude-WSL.ps1" -Mode %~1
goto :eof
:launch_run
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0outputs\Start-Claude-WSL.ps1" -Mode Run -Command %*
goto :eof
:help
echo Usage: .\Claude-WSL [command]
echo.
echo Set up
echo   setup, panel    Open the control panel: install, update, proxy and fixed IP (default)
echo   reinstall       The same without the panel: back up, delete, install and restore
echo   uninstall       Back up personal files, then remove everything
echo   check           Check this computer without changing anything
echo   install-apps    Install Claude Code and the selected applications
echo.
echo Use
echo   shell           Open the isolated shell
echo   offline         Open the shell without network, for tasks that still run in tmux
echo   code [PROJECT]  Start Claude Code, for example: code my-app --continue
echo   login           Sign in to Claude
echo   keyring         Remember or forget the default Linux keyring password
echo   desktop         Open Claude Desktop
echo   browser         Open Firefox
echo   files           Open the file manager
echo   trial           Open the Xfce desktop
echo   import-files    Copy files into the workspace
echo   import-folder   Copy a folder into the workspace
echo   import-project  Copy a project folder into projects, without node_modules
echo   paste           Copy the image or files on the clipboard into the workspace
echo   export [NAME]   Save a project as a ZIP file in the Windows downloads folder
echo   clean-imports   List and delete earlier imports
echo   forward PORT    Open a development server of the workspace in Windows
echo.
echo Maintain
echo   diagnose        Collect errors and states in one file, without passwords
echo   status          Show whether the network is open, and why not
echo   maintenance     Open a root shell behind the fixed exit
echo   update          Update Ubuntu, Node.js and the installed applications
echo   update-desktop  Update Claude Desktop
echo   stop            Stop Claude-WSL and its proxy
exit /b 0
:finish
set "result=%errorlevel%"
:finished
if not "%result%"=="0" pause & exit /b %result%
rem Set by the panel for windows whose result has to be read.
if defined CLAUDE_WSL_HOLD pause
exit /b %result%
