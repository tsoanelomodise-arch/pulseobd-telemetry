@echo off
title PulseOBD — Multi-VIN Read-Only Telemetry & Project Archive Bridge
echo ============================================================================
echo   PulseOBD — Strictly Read-Only OBD-II Studio + Project Archive Bridge
echo   Default COM Port: COM3 @ 38400 8N1 (Auto Mode 01/06/09/UDS Read-Only)
echo   Project History : .\vehicle_history\^<VIN^>\ (Auto-Discovers Each Car)
echo   Cloud Relay     : Optional Auto-TX (Firebase / ntfy / Supabase)
echo ============================================================================
echo.
echo [1] Starting COM3 Read-Only Bridge on http://localhost:8765 ...
echo     (Zero Re-Pairing + Auto Ignition Watch + Per-VIN History + BT Audio Coexistence)
start "" /B powershell -NoProfile -ExecutionPolicy Bypass -Command "for($i=0;$i -lt 25;$i++){try{$null=Invoke-WebRequest -UseBasicParsing 'http://localhost:8765/api/status' -TimeoutSec 1; Start-Process 'http://localhost:8765/'; exit}catch{}; Start-Sleep -Milliseconds 250}; Start-Process '%~dp0PulseOBD_Studio.html'"
echo [2] Opening PulseOBD Studio at http://localhost:8765/ (persistent browser permissions)...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0bridge\start_obd_web_bridge.ps1"
if errorlevel 1 powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start_obd_web_bridge.ps1"
pause
