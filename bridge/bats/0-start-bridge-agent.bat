@echo off
rem 0-start-bridge-agent.bat - start file-bridge agent hidden on this server
powershell -NoProfile -ExecutionPolicy Bypass -File "\\tsclient\D\rdp-bridge\start-agent-payload.ps1"
pause
