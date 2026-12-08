@echo off
rem Test Colab SSH connection using a CPU runtime (no GPU / minimal CU) and stop it automatically.
setlocal
chcp 65001 >nul
if not defined STRATA_WSL_DISTRO set "STRATA_WSL_DISTRO=Ubuntu"
wsl.exe -d %STRATA_WSL_DISTRO% --cd "%~dp0." -- bash -lc "bash ./test-cpu-ssh.sh"
echo.
pause
