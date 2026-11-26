@echo off
setlocal
rem Push the independent public integration repository.
rem Run after creating the GitHub repo.

set "ROOT=%~dp0.."
cd /d "%ROOT%\eswap-public-integrations" || goto fail

git remote get-url origin >nul 2>&1
if errorlevel 1 (
  git remote add origin https://github.com/EAbdelilah/eswap-public-integrations.git || goto fail
) else (
  git remote set-url origin https://github.com/EAbdelilah/eswap-public-integrations.git || goto fail
)

git push -u origin main || goto fail
echo Public URL: https://github.com/EAbdelilah/eswap-public-integrations
exit /b 0

:fail
echo ERROR: failed to push public integrations repository 1>&2
exit /b 1
