package za.co.pulseobd.studio;

import android.Manifest;
import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCallback;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Build;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * Native Android OBD-II Bluetooth Manager supporting BOTH:
 *  - Classic Bluetooth SPP (RFCOMM UUID 00001101-0000-1000-8000-00805F9B34FB) for ELM327/OBDII adapters
 *  - Bluetooth Low Energy (BLE GATT FFF0 / FFE0 / Nordic UART) for BLE ELM327 adapters
 *
 * Enforces the Mandatory Read-Only OBD-II Firewall before transmitting any command,
 * and persists the paired adapter MAC address permanently in SharedPreferences.
 */
public class ObdBluetoothManager {
    private static final String TAG = "PulseOBD-BT";
    private static final String PREFS_NAME = "pulseobd_native_bt";
    private static final String KEY_MAC = "saved_mac";
    private static final String KEY_NAME = "saved_name";
    private static final String KEY_TRANSPORT = "saved_transport";

    private static final UUID SPP_UUID = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB");
    private static final UUID CCCD_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB");
    private static final Set<String> PREFERRED_BLE_SERVICES = new HashSet<>(Arrays.asList(
            "0000fff0-0000-1000-8000-00805f9b34fb",
            "0000ffe0-0000-1000-8000-00805f9b34fb",
            "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
    ));

    private static final String[] ALLOWED_AT_PREFIXES = new String[] {
            "ATZ", "ATI", "AT@1", "ATRV", "ATE0", "ATL0", "ATS0", "ATS1",
            "ATH0", "ATH1", "ATSP0", "ATSP6", "ATST", "ATAT", "ATDP", "ATDPN",
            "ATSH", "ATCRA", "ATFCSH", "ATFCSD", "ATFCSM", "ATCM", "ATCF", "ATMA", "ATD"
    };
    private static final Set<String> ALLOWED_MODES = new HashSet<>(Arrays.asList(
            "01", "02", "03", "05", "06", "07", "09", "0A", "22"
    ));
    private static final Set<String> BLOCKED_MODES = new HashSet<>(Arrays.asList(
            "04", "08", "10", "11", "14", "27", "28", "2E", "31", "34", "36", "37"
    ));

    public interface StatusListener {
        void onStatusEvent(String jsonPayload);
    }

    public interface CommandCallback {
        void onResult(boolean ok, String resultOrError);
    }

    private final Context appContext;
    private final SharedPreferences prefs;
    private final StatusListener statusListener;
    private final ExecutorService ioExecutor = Executors.newSingleThreadExecutor();

    // Classic SPP state
    private BluetoothSocket sppSocket;
    private InputStream sppIn;
    private OutputStream sppOut;

    // BLE GATT state
    private BluetoothGatt bleGatt;
    private BluetoothGattCharacteristic bleWriteChar;
    private BluetoothGattCharacteristic bleNotifyChar;
    private volatile boolean bleConnected = false;
    private final Object bleRxLock = new Object();
    private final StringBuilder bleRxBuf = new StringBuilder();
    private volatile CountDownLatch bleConnectLatch;
    private volatile CountDownLatch bleServicesLatch;
    private volatile CountDownLatch bleWriteLatch;

    private volatile String activeMac = "";
    private volatile String activeName = "";
    private volatile String activeTransport = "";

    public ObdBluetoothManager(Context context, StatusListener listener) {
        this.appContext = context.getApplicationContext();
        this.prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.statusListener = listener;
    }

    public static String sanitizeAndValidateReadOnly(String rawCmd) {
        if (rawCmd == null) return null;
        String clean = rawCmd.replaceAll("\\s+", "").toUpperCase(Locale.US);
        if (clean.isEmpty()) return null;
        if (clean.startsWith("AT")) {
            for (String prefix : ALLOWED_AT_PREFIXES) {
                if (clean.startsWith(prefix)) return clean;
            }
            return null;
        }
        if (clean.length() < 2) return null;
        String mode = clean.substring(0, 2);
        if (BLOCKED_MODES.contains(mode)) return null;
        if (!ALLOWED_MODES.contains(mode)) return null;
        // Re-insert space for AT/header commands not needed; hex OBD queries are compact
        return clean;
    }

    private BluetoothAdapter getAdapter() {
        BluetoothManager mgr = (BluetoothManager) appContext.getSystemService(Context.BLUETOOTH_SERVICE);
        return mgr != null ? mgr.getAdapter() : BluetoothAdapter.getDefaultAdapter();
    }

    public boolean hasBluetoothConnectPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT)
                    == PackageManager.PERMISSION_GRANTED;
        }
        return true;
    }

    public boolean hasBluetoothScanPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN)
                    == PackageManager.PERMISSION_GRANTED;
        }
        return true;
    }

    @SuppressLint("MissingPermission")
    public String getBondedDevicesJson() {
        JSONArray arr = new JSONArray();
        try {
            if (!hasBluetoothConnectPermission()) return arr.toString();
            BluetoothAdapter adapter = getAdapter();
            if (adapter == null || !adapter.isEnabled()) return arr.toString();
            Set<BluetoothDevice> bonded = adapter.getBondedDevices();
            if (bonded != null) {
                for (BluetoothDevice dev : bonded) {
                    if (dev == null) continue;
                    JSONObject obj = new JSONObject();
                    obj.put("mac", dev.getAddress() != null ? dev.getAddress() : "");
                    obj.put("name", dev.getName() != null ? dev.getName() : "Bluetooth Device");
                    int type = dev.getType();
                    String tr = "auto";
                    if (type == BluetoothDevice.DEVICE_TYPE_CLASSIC) tr = "classic";
                    else if (type == BluetoothDevice.DEVICE_TYPE_LE) tr = "ble";
                    obj.put("transport", tr);
                    arr.put(obj);
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "getBondedDevicesJson error: " + t.getMessage());
        }
        return arr.toString();
    }

    public String getSavedDeviceJson() {
        try {
            String mac = prefs.getString(KEY_MAC, "");
            if (mac == null || mac.trim().isEmpty()) return "";
            JSONObject obj = new JSONObject();
            obj.put("mac", mac);
            obj.put("name", prefs.getString(KEY_NAME, "OBDII"));
            obj.put("transport", prefs.getString(KEY_TRANSPORT, "auto"));
            return obj.toString();
        } catch (Throwable t) {
            return "";
        }
    }

    public void saveDeviceRecord(String mac, String name, String transport) {
        prefs.edit()
                .putString(KEY_MAC, mac != null ? mac.trim() : "")
                .putString(KEY_NAME, (name != null && !name.trim().isEmpty()) ? name.trim() : "OBDII")
                .putString(KEY_TRANSPORT, (transport != null && !transport.trim().isEmpty()) ? transport.trim() : "auto")
                .apply();
    }

    public void forgetSavedDevice() {
        prefs.edit().remove(KEY_MAC).remove(KEY_NAME).remove(KEY_TRANSPORT).apply();
    }

    public String getSavedMac() {
        String m = prefs.getString(KEY_MAC, "");
        return m != null ? m.trim() : "";
    }

    public boolean isConnected() {
        return (sppSocket != null && sppSocket.isConnected()) || (bleGatt != null && bleConnected && bleWriteChar != null);
    }

    public void connectAsync(final String mac, final String name, final String requestedTransport, final CommandCallback cb) {
        ioExecutor.execute(() -> {
            try {
                if (!hasBluetoothConnectPermission()) {
                    cb.onResult(false, "Bluetooth permission not granted yet — allow Nearby Devices in Android prompt.");
                    return;
                }
                BluetoothAdapter adapter = getAdapter();
                if (adapter == null) {
                    cb.onResult(false, "Bluetooth hardware unavailable on this device.");
                    return;
                }
                if (!adapter.isEnabled()) {
                    cb.onResult(false, "Phone Bluetooth is turned OFF — enable Bluetooth to connect automatically.");
                    return;
                }
                if (mac == null || mac.trim().isEmpty()) {
                    cb.onResult(false, "No Bluetooth MAC address selected.");
                    return;
                }

                // Persist selected adapter immediately so it survives even if car ignition is currently OFF
                saveDeviceRecord(mac, name, requestedTransport);

                // Close any previous socket/GATT cleanly
                disconnectInternal(false, "");

                BluetoothDevice device = adapter.getRemoteDevice(mac.trim().toUpperCase(Locale.US));
                String resolvedName = (name != null && !name.trim().isEmpty()) ? name.trim() : safeDeviceName(device);
                String tr = (requestedTransport == null || requestedTransport.trim().isEmpty())
                        ? "auto"
                        : requestedTransport.trim().toLowerCase(Locale.US);

                int devType = safeDeviceType(device);
                String usedTransport;

                if ("ble".equals(tr) || ("auto".equals(tr) && devType == BluetoothDevice.DEVICE_TYPE_LE)) {
                    connectBleBlocking(device);
                    usedTransport = "ble";
                } else if ("classic".equals(tr)) {
                    connectClassicSppBlocking(adapter, device);
                    usedTransport = "classic";
                } else {
                    // Dual-mode or unknown: try Classic SPP first (handles OBDII ELM327 v1.5/v2.1), fallback to BLE GATT
                    try {
                        connectClassicSppBlocking(adapter, device);
                        usedTransport = "classic";
                    } catch (Exception sppErr) {
                        Log.w(TAG, "Classic SPP connect failed, attempting BLE GATT fallback: " + sppErr.getMessage());
                        disconnectInternal(false, "");
                        connectBleBlocking(device);
                        usedTransport = "ble";
                    }
                }

                activeMac = device.getAddress();
                activeName = resolvedName;
                activeTransport = usedTransport;
                saveDeviceRecord(activeMac, activeName, usedTransport);

                JSONObject out = new JSONObject();
                out.put("ok", true);
                out.put("mac", activeMac);
                out.put("name", activeName);
                out.put("transport", usedTransport);
                emitStatus("connected", activeMac, activeName, usedTransport, "");
                cb.onResult(true, out.toString());
            } catch (Throwable t) {
                disconnectInternal(false, "");
                cb.onResult(false, t.getMessage() != null ? t.getMessage() : "Bluetooth connection failed");
            }
        });
    }

    @SuppressLint("MissingPermission")
    private String safeDeviceName(BluetoothDevice device) {
        try {
            String n = device.getName();
            return (n != null && !n.trim().isEmpty()) ? n.trim() : "OBDII";
        } catch (Throwable t) {
            return "OBDII";
        }
    }

    @SuppressLint("MissingPermission")
    private int safeDeviceType(BluetoothDevice device) {
        try {
            return device.getType();
        } catch (Throwable t) {
            return BluetoothDevice.DEVICE_TYPE_UNKNOWN;
        }
    }

    @SuppressLint("MissingPermission")
    private void connectClassicSppBlocking(BluetoothAdapter adapter, BluetoothDevice device) throws Exception {
        if (hasBluetoothScanPermission()) {
            try {
                if (adapter.isDiscovering()) adapter.cancelDiscovery();
            } catch (Throwable ignored) {}
        }

        BluetoothSocket sock = null;
        Exception lastErr = null;

        // 1. Standard secure RFCOMM SPP
        try {
            sock = device.createRfcommSocketToServiceRecord(SPP_UUID);
            sock.connect();
        } catch (Exception e1) {
            lastErr = e1;
            closeQuietly(sock);
            sock = null;
        }

        // 2. Insecure RFCOMM SPP (required by many ELM327 v1.5 / v2.1 OBDII adapters)
        if (sock == null) {
            try {
                sock = device.createInsecureRfcommSocketToServiceRecord(SPP_UUID);
                sock.connect();
            } catch (Exception e2) {
                lastErr = e2;
                closeQuietly(sock);
                sock = null;
            }
        }

        // 3. Direct RFCOMM channel 1 reflection fallback
        if (sock == null) {
            try {
                Method m = device.getClass().getMethod("createRfcommSocket", int.class);
                sock = (BluetoothSocket) m.invoke(device, 1);
                if (sock != null) sock.connect();
            } catch (Exception e3) {
                lastErr = e3;
                closeQuietly(sock);
                sock = null;
            }
        }

        if (sock == null || !sock.isConnected()) {
            throw new IOException("Classic BT SPP unreachable (" + (lastErr != null ? lastErr.getMessage() : "adapter sleeping") + ")");
        }

        sppSocket = sock;
        sppIn = sock.getInputStream();
        sppOut = sock.getOutputStream();
    }

    @SuppressLint("MissingPermission")
    private void connectBleBlocking(BluetoothDevice device) throws Exception {
        bleConnected = false;
        bleWriteChar = null;
        bleNotifyChar = null;
        synchronized (bleRxLock) {
            bleRxBuf.setLength(0);
        }
        bleConnectLatch = new CountDownLatch(1);
        bleServicesLatch = new CountDownLatch(1);

        BluetoothGattCallback gattCb = new BluetoothGattCallback() {
            @Override
            public void onConnectionStateChange(BluetoothGatt gatt, int status, int newState) {
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    bleConnected = true;
                    CountDownLatch cl = bleConnectLatch;
                    if (cl != null) cl.countDown();
                    try { gatt.discoverServices(); } catch (Throwable ignored) {}
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    boolean wasConnected = bleConnected;
                    bleConnected = false;
                    CountDownLatch cl = bleConnectLatch;
                    if (cl != null) cl.countDown();
                    CountDownLatch sl = bleServicesLatch;
                    if (sl != null) sl.countDown();
                    if (wasConnected) {
                        emitStatus("disconnected", activeMac, activeName, "ble", "GATT disconnected (status " + status + ")");
                    }
                }
            }

            @Override
            public void onServicesDiscovered(BluetoothGatt gatt, int status) {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    selectBleCharacteristics(gatt);
                }
                CountDownLatch sl = bleServicesLatch;
                if (sl != null) sl.countDown();
            }

            @Override
            public void onCharacteristicChanged(BluetoothGatt gatt, BluetoothGattCharacteristic characteristic) {
                byte[] val = characteristic.getValue();
                appendBleRx(val);
            }

            @Override
            public void onCharacteristicChanged(BluetoothGatt gatt, BluetoothGattCharacteristic characteristic, byte[] value) {
                appendBleRx(value);
            }

            @Override
            public void onCharacteristicWrite(BluetoothGatt gatt, BluetoothGattCharacteristic characteristic, int status) {
                CountDownLatch wl = bleWriteLatch;
                if (wl != null) wl.countDown();
            }
        };

        bleGatt = device.connectGatt(appContext, false, gattCb, BluetoothDevice.TRANSPORT_LE);
        if (bleGatt == null) {
            throw new IOException("BLE GATT could not initialize");
        }
        if (!bleConnectLatch.await(8, TimeUnit.SECONDS) || !bleConnected) {
            throw new IOException("BLE GATT connect timed out (adapter sleeping / out of range)");
        }
        if (!bleServicesLatch.await(6, TimeUnit.SECONDS) || bleWriteChar == null || bleNotifyChar == null) {
            throw new IOException("OBD-II BLE GATT UART service (FFF0/FFE0/Nordic) not found on device");
        }

        // Enable notifications on notify characteristic + CCCD descriptor
        bleGatt.setCharacteristicNotification(bleNotifyChar, true);
        BluetoothGattDescriptor cccd = bleNotifyChar.getDescriptor(CCCD_UUID);
        if (cccd != null) {
            byte[] enableVal = ((bleNotifyChar.getProperties() & BluetoothGattCharacteristic.PROPERTY_NOTIFY) != 0)
                    ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                    : BluetoothGattDescriptor.ENABLE_INDICATION_VALUE;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                bleGatt.writeDescriptor(cccd, enableVal);
            } else {
                cccd.setValue(enableVal);
                bleGatt.writeDescriptor(cccd);
            }
            Thread.sleep(150);
        }
    }

    private void selectBleCharacteristics(BluetoothGatt gatt) {
        List<BluetoothGattService> services = gatt.getServices();
        if (services == null) return;
        // Pass 1: known OBD BLE UART services (FFF0, FFE0, Nordic UART)
        for (BluetoothGattService svc : services) {
            if (PREFERRED_BLE_SERVICES.contains(svc.getUuid().toString().toLowerCase(Locale.US))) {
                if (assignCharsFromService(svc)) return;
            }
        }
        // Pass 2: any custom non-standard service offering both write + notify/indicate
        for (BluetoothGattService svc : services) {
            String u = svc.getUuid().toString().toLowerCase(Locale.US);
            if (u.startsWith("00001800") || u.startsWith("00001801") || u.startsWith("0000180a")) continue;
            if (assignCharsFromService(svc)) return;
        }
    }

    private boolean assignCharsFromService(BluetoothGattService svc) {
        BluetoothGattCharacteristic foundWrite = null;
        BluetoothGattCharacteristic foundNotify = null;
        for (BluetoothGattCharacteristic c : svc.getCharacteristics()) {
            int props = c.getProperties();
            boolean canWrite = (props & (BluetoothGattCharacteristic.PROPERTY_WRITE | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE)) != 0;
            boolean canNotify = (props & (BluetoothGattCharacteristic.PROPERTY_NOTIFY | BluetoothGattCharacteristic.PROPERTY_INDICATE)) != 0;
            if (canWrite && foundWrite == null) foundWrite = c;
            if (canNotify && foundNotify == null) foundNotify = c;
        }
        if (foundWrite != null && foundNotify != null) {
            bleWriteChar = foundWrite;
            bleNotifyChar = foundNotify;
            return true;
        }
        return false;
    }

    private void appendBleRx(byte[] bytes) {
        if (bytes == null || bytes.length == 0) return;
        String chunk = new String(bytes, StandardCharsets.UTF_8);
        synchronized (bleRxLock) {
            bleRxBuf.append(chunk);
            bleRxLock.notifyAll();
        }
    }

    public void sendCommandAsync(final String rawCmd, final int timeoutMs, final CommandCallback cb) {
        ioExecutor.execute(() -> {
            String clean = sanitizeAndValidateReadOnly(rawCmd);
            if (clean == null) {
                cb.onResult(false, "STRICTLY READ-ONLY FIREWALL BLOCKED COMMAND: " + rawCmd);
                return;
            }
            int boundedTimeout = Math.max(400, Math.min(8000, timeoutMs > 0 ? timeoutMs : 1800));
            try {
                if (sppSocket != null && sppSocket.isConnected() && sppIn != null && sppOut != null) {
                    String resp = sendSppCommandBlocking(clean, boundedTimeout);
                    cb.onResult(true, resp);
                    return;
                }
                if (bleGatt != null && bleConnected && bleWriteChar != null) {
                    String resp = sendBleCommandBlocking(clean, boundedTimeout);
                    cb.onResult(true, resp);
                    return;
                }
                cb.onResult(false, "Bluetooth adapter is not connected");
            } catch (Throwable t) {
                cb.onResult(false, t.getMessage() != null ? t.getMessage() : "Bluetooth I/O error");
            }
        });
    }

    private String sendSppCommandBlocking(String cleanCmd, int timeoutMs) throws Exception {
        // Drain any stale bytes before issuing the new command
        int avail = sppIn.available();
        if (avail > 0) {
            byte[] junk = new byte[Math.min(avail, 1024)];
            sppIn.read(junk);
        }

        byte[] tx = (cleanCmd + "\r").getBytes(StandardCharsets.US_ASCII);
        sppOut.write(tx);
        sppOut.flush();

        StringBuilder sb = new StringBuilder();
        byte[] buf = new byte[256];
        long deadline = System.currentTimeMillis() + timeoutMs;
        while (System.currentTimeMillis() < deadline) {
            if (sppSocket == null || !sppSocket.isConnected()) {
                throw new IOException("SPP socket closed");
            }
            int ready = sppIn.available();
            if (ready > 0) {
                int n = sppIn.read(buf, 0, Math.min(buf.length, ready));
                if (n < 0) throw new IOException("SPP stream EOF");
                if (n > 0) {
                    sb.append(new String(buf, 0, n, StandardCharsets.US_ASCII));
                    if (sb.indexOf(">") >= 0) break;
                }
            } else {
                Thread.sleep(15);
            }
        }
        return sb.toString().replace('\r', '\n').replace(">", "").trim();
    }

    @SuppressLint("MissingPermission")
    private String sendBleCommandBlocking(String cleanCmd, int timeoutMs) throws Exception {
        synchronized (bleRxLock) {
            bleRxBuf.setLength(0);
        }
        byte[] payload = (cleanCmd + "\r").getBytes(StandardCharsets.US_ASCII);
        boolean canNoResp = (bleWriteChar.getProperties() & BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0;
        int writeType = canNoResp
                ? BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                : BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT;

        for (int offset = 0; offset < payload.length; offset += 20) {
            int len = Math.min(20, payload.length - offset);
            byte[] chunk = Arrays.copyOfRange(payload, offset, offset + len);
            bleWriteLatch = new CountDownLatch(1);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                bleGatt.writeCharacteristic(bleWriteChar, chunk, writeType);
            } else {
                bleWriteChar.setWriteType(writeType);
                bleWriteChar.setValue(chunk);
                bleGatt.writeCharacteristic(bleWriteChar);
            }
            if (!canNoResp) {
                bleWriteLatch.await(1200, TimeUnit.MILLISECONDS);
            }
        }

        long deadline = System.currentTimeMillis() + timeoutMs;
        synchronized (bleRxLock) {
            while (bleRxBuf.indexOf(">") < 0) {
                long rem = deadline - System.currentTimeMillis();
                if (rem <= 0 || !bleConnected) break;
                bleRxLock.wait(Math.min(rem, 120));
            }
            String res = bleRxBuf.toString();
            bleRxBuf.setLength(0);
            return res.replace('\r', '\n').replace(">", "").trim();
        }
    }

    public void disconnectAsync() {
        ioExecutor.execute(() -> disconnectInternal(true, "user_disconnect"));
    }

    @SuppressLint("MissingPermission")
    private void disconnectInternal(boolean emitEvent, String reason) {
        closeQuietly(sppIn);
        closeQuietly(sppOut);
        closeQuietly(sppSocket);
        sppIn = null;
        sppOut = null;
        sppSocket = null;

        if (bleGatt != null) {
            try { bleGatt.disconnect(); } catch (Throwable ignored) {}
            try { bleGatt.close(); } catch (Throwable ignored) {}
            bleGatt = null;
        }
        bleConnected = false;
        bleWriteChar = null;
        bleNotifyChar = null;

        if (emitEvent) {
            emitStatus("disconnected", activeMac, activeName, activeTransport, reason);
        }
    }

    private void emitStatus(String event, String mac, String name, String transport, String reason) {
        if (statusListener == null) return;
        try {
            JSONObject obj = new JSONObject();
            obj.put("event", event);
            obj.put("mac", mac != null ? mac : "");
            obj.put("name", name != null ? name : "");
            obj.put("transport", transport != null ? transport : "");
            obj.put("reason", reason != null ? reason : "");
            statusListener.onStatusEvent(obj.toString());
        } catch (Throwable ignored) {}
    }

    private void closeQuietly(java.io.Closeable c) {
        if (c == null) return;
        try { c.close(); } catch (Throwable ignored) {}
    }

    public void shutdown() {
        disconnectInternal(false, "shutdown");
        ioExecutor.shutdownNow();
    }
}
