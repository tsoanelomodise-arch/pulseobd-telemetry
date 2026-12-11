# PulseOBD — Multi-Vehicle Cloud & Project-Folder OBD-II Telemetry Studio

**Strictly Read-Only** Apple/Adobe-inspired OBD-II diagnostic & live drive telemetry studio supporting all **124 available vehicle variables** (Mode 01/02/03/06/07/09/0A + UDS `0x22`), **6 synchronized zero-jitter real-time charts**, **per-VIN project folder archiving** (`vehicle_history/<VIN>/`), **Bluetooth Multi-Device & Car Audio Coexistence**, and **optional VIN-Based Cloud Telemetry Streaming**.

## Per-Vehicle Project Folder Archiving (`vehicle_history/`)
- **Individual Record per New Vehicle:** Whenever a vehicle is connected via COM3 Bridge, Web Bluetooth, Web Serial, JSON dump import, or the `+ Add / Switch Vehicle` button, PulseOBD automatically identifies its VIN (`0902` / `22F190`), ECU part number (`22F187`), engine code (`22F197`), CALID (`0904`), and CVN (`0906`), creating an isolated subfolder:
  - `vehicle_history/vehicles_index.json` — Master index of all recorded vehicles & latest summaries
  - `vehicle_history/<VIN>/vehicle_profile.json` — ECU metadata & trip index for that vehicle
  - `vehicle_history/<VIN>/latest.json` — Most recent telemetry frame for that VIN
  - `vehicle_history/<VIN>/sessions/<sessionId>.json` — Full timestamped drive/diagnostic logs (plus `rawDump` frames when captured)
  - `vehicle_history/<VIN>/service_log.json` — Per-VIN Service & Maintenance Log, odometer checkpoints, and read-only pre-service OBD-II inspection snapshots
- **Browser Direct Project Folder Link:** On desktop/Android Chrome or Edge, click **Link Project Folder** in the **History** tab and select your project folder (or `vehicle_history/`) so browser BLE/Serial sessions and Service records write individual JSON files directly to disk alongside `PulseOBD_DriveDB` IndexedDB.
- **Automatic Windows Bridge Persistence & HTTP API:** [`bridge/start_obd_web_bridge.ps1`](bridge/start_obd_web_bridge.ps1) automatically queries `0902`/`0904`/`0906`/`090A`/`22F187..F1A3` at startup, writes into `vehicle_history/<VIN>/`, and exposes CORS-enabled endpoints:
  - `GET /api/live` & `GET /api/snapshot` & `GET /api/scan-dtcs` — Live telemetry stream with active vehicle, Mode `03`/`07`/`0A`/`0202` read-only DTC sweeps, and Bluetooth coexistence metadata (`btCoexist`)
  - `POST /api/bt-yield` & `POST /api/bt-unlock` & `POST /api/bt-resume` & `POST /api/bt-config` — Cooperative BT RF yield (default 20s), manual COM3 release (`Unlock`), instant resume, and live profile switching (`coexist`, `audio_priority`, `shared_release`, `performance`)
  - `GET /api/vehicles` — Master `vehicles_index.json`
  - `GET /api/vehicle-history?vin=<VIN>[&session=<ID>]` — Per-VIN profile, latest snapshot, or full session frames
  - `POST /api/save-history` — Persist browser-recorded sessions straight into `vehicle_history/<VIN>/`
  - `GET /api/service-log?vin=<VIN>` & `POST /api/save-service` — Read and persist per-VIN maintenance history (`vehicle_history/<VIN>/service_log.json`)
  - `GET /vehicle_history/...` — Static access to archived JSON files

## Additional Features
- **Fault Codes (DTC Scanner) & Active Findings (`Health` Tab):** Strictly read-only OBD-II fault code scanner & SAE J2012 decoder covering **Confirmed (`Mode 03`)**, **Pending (`Mode 07`)**, **Permanent (`Mode 0A`)**, and **Freeze Frame (`Mode 0202`)** across Web Bluetooth (BLE), Web Serial (COM3), Windows Bridge (`/api/scan-dtcs`), and captured dumps, plus an 80+ code diagnostic catalog with probable causes, direct 1-tap links to matching Common Issue Fix Manuals, instant DTC code lookup, live telemetry/readiness advisories, and JSON fault report export (`Mode 04` clear stays permanently blocked).
- **Vehicle Service, Mileage Tracker, Cost Tracker, User Manuals & Automated Pre-Service Health Engine (`Service` & `6 Graphs` Tabs):** Evaluates live/captured OBD-II telemetry (`0101` DTCs & readiness, `0130`/`0131` clear-code audit, `0142`/`ATRV` 12V battery & alternator health, coolant thermal balance, fuel trims + HPFP rail pressure, Mode 06 `06A2–06A5` cylinder EWMA misfires & `0641/0642` O2 heater resistance, fuel reserve), displays copy-ready ECU/engine parts reference (`04E906027LH` / `R4 1.2l TFS`), provides a per-VIN **Mileage, Trip & Fuel Economy Tracker** (odometer checkpoints, SVG mileage progression chart, daily/annual km projections, measured `L/100 km`, live OBD trip auto-commit, and CSV export) synced with `6 Graphs` and maintenance countdowns, includes a built-in searchable **User Manuals Library** (12 step-by-step Service Item Manuals with torques/specs + 10 Common Issue Fix Manuals with live OBD-II auto-suggestions + user-authored Custom Manuals + interactive step checklists & printable view), tracks cumulative/YTD/average/per-category service spend, supports uploading or camera-capturing service photos/receipts with inline thumbnails & full-screen lightbox previews, and archives per-VIN records to IndexedDB, `vehicle_history/<VIN>/service_log.json`, and optional Firebase (`/vehicles/<VIN>/service_log.json`).
- **Strictly Read-Only Safety Firewall:** Permanently blocks `Mode 04` / `14`, ECU resets, coding, adaptations, and write commands across both Web Bluetooth/Serial JS and [`bridge/start_obd_web_bridge.ps1`](bridge/start_obd_web_bridge.ps1).
- **Authentic Stopped & Engine-Off Telemetry:** Static captures and stopped/engine-off states stay frozen without fake sine motion and clearly separate active sensors (`ATRV` Pin 16 battery voltage, barometric/resting MAP, fuel tank level, thermal sensors, KOEO pedal, BT/Cloud) from stopped engine subsystems (`0 RPM`, `0 km/h`, `0.00 L/h` fuel flow, alternator off, closed-loop O2 off).
- **Optional VIN-Based Cloud Sync (Firebase / ntfy / Supabase / Webhook):** Project folder storage works 100% locally without any cloud configuration. Whenever desired, apply or paste a Firebase RTDB URL once (stored privately in browser `localStorage` or untracked `bridge/firebase.local.json`) to auto-sync `/vehicles/<VIN>/latest.json` and `/history/`.
- **Keep Mobile Screen Active While Running:** Automatically acquires the Screen Wake Lock API on startup, re-arms on return from background/tab switch or first touch, provides a 1-tap `SCREEN ON` pill in the header and `Bluetooth` tab, and falls back to a silent zero-audio loop (`disableRemotePlayback`) on browsers/WebViews without native Wake Lock without interrupting car Bluetooth audio.
- **Permanent Once-Only Bluetooth Pairing & Automatic Ignition-ON Activation (Android / iOS / Windows):** Pair once via Web Bluetooth (`navigator.bluetooth.getDevices()` + serialized non-thrashing `watchAdvertisements()` ignition beacon listener + 1-tap `chrome://flags/#enable-web-bluetooth-new-permissions-backend` helper when Chrome clears permissions on close), Web Serial (`navigator.serial.getPorts()` + multi-port BT SPP COM fallback + OS hotplug `connect` listener), or the local Windows `COM3` Bridge (`Launch_PulseOBD.bat` opens `http://localhost:8765/` so browser permissions persist instead of resetting on `file://`, adds Private Network Access CORS headers for HTTPS GitHub Pages access, and automatically resets stale RFCOMM/SerialPort handles in `IGNITION STANDBY`). PulseOBD never prompts for re-pairing unless you explicitly click **Unpair / Forget**, never blacklists PIDs while the ECU is asleep, and automatically wakes VIN/PID discovery, live telemetry, auto-trip recording, and optional Cloud TX the moment vehicle ignition turns ON. Built on a serialized GATT command FIFO (`writeValueWithoutResponse`), bounded `gatt.connect()` cancellation timeouts, true post-poll RF idle rest windows, `Unlock / Release BT` + `Yield 20s` buttons, and **Shared BT Unlock (`shared_release` / `-ReleaseBetweenPolls`)** so car stereo audio (A2DP), hands-free calls (HFP), earbuds, and smartwatches stay uninterrupted.
- **Synchronized Multi-View Deployment:** Run `./sync_all_views.sh` to validate JS, audit zero private URLs, rebuild offline standalone `PulseOBD_Studio.html` & `index.html`, mirror `vehicle_history/` + HTML + bridge files to Google Drive, and deploy to GitHub Pages.

## Usage Examples for `start_obd_web_bridge.ps1`
```powershell
# 1. Default Project Folder Archive + Balanced BT Coexistence (750ms RF rest after fast 8-PID sweep)
.\bridge\start_obd_web_bridge.ps1

# 2. Shared BT Unlock Mode (opens COM3 per fast burst, closes COM3 between polls so Windows BT pairs any 2nd Classic device freely)
.\bridge\start_obd_web_bridge.ps1 -BtCoexistMode shared_release -ReleaseBetweenPolls $true

# 3. Audio / Multi-BT Priority Profile (48ms inter-PID gap + 1100ms true idle rest)
.\bridge\start_obd_web_bridge.ps1 -BtCoexistMode audio_priority

# 4. Explicit VIN Firebase Realtime Database Stream (/vehicles/<VIN>/latest.json + /history/)
.\bridge\start_obd_web_bridge.ps1 -CloudProvider firebase -CloudUrl "https://your-project-default-rtdb.firebaseio.com" -CloudChannel "AAVZZZ6RZHU112564"

# 5. Supabase Table Stream
.\bridge\start_obd_web_bridge.ps1 -CloudProvider supabase -CloudUrl "https://your-ref.supabase.co" -SupabaseTable "pulseobd_telemetry" -CloudApiKey "<SUPABASE_ANON_KEY>" -CloudChannel "AAVZZZ6RZHU112564"
```
