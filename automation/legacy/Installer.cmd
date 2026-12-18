@echo off
setlocal
"%~dp0Platform.exe" %*
if not "%errorlevel%"=="80" exit /b %errorlevel%
"%~dp0Modern.cmd" %*
