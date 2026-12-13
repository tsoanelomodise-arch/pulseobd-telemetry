package za.co.pulseobd.studio;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.provider.Settings;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;

import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * PulseOBD Native Android Host Activity.
 * Serves bundled PulseOBD Studio offline over a secure local HTTPS origin (https://pulseobd.app/)
 * so IndexedDB, localStorage, Camera/Gallery service photos, and Cloud sync work identically,
 * while exposing native Classic Bluetooth SPP + BLE permanent auto-pairing via window.PulseOBDAndroid.
 */
public class MainActivity extends Activity {
    private static final String APP_HOST = "pulseobd.app";
    private static final String START_URL = "https://" + APP_HOST + "/index.html";
    private static final String NOTIF_CHANNEL_ID = "pulseobd_maintenance";
    private static final int REQ_CODE_PERMISSIONS = 2001;
    private static final int REQ_CODE_FILE_CHOOSER = 2002;
    private static final int REQ_CODE_CAMERA_WEB = 2003;
    private static final int REQ_CODE_NOTIFICATIONS = 2004;

    private WebView webView;
    private ObdBluetoothManager btManager;
    private ValueCallback<Uri[]> pendingFileCallback;
    private Uri pendingCameraImageUri;
    private PermissionRequest pendingWebPermissionRequest;
    private boolean btReceiverRegistered = false;

    private final BroadcastReceiver btBroadcastReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (intent == null || intent.getAction() == null) return;
            String action = intent.getAction();
            try {
                if (BluetoothAdapter.ACTION_STATE_CHANGED.equals(action)) {
                    int state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR);
                    if (state == BluetoothAdapter.STATE_ON) {
                        dispatchNativeStatus("{\"event\":\"bt_enabled\"}");
                    }
                } else if (BluetoothDevice.ACTION_ACL_CONNECTED.equals(action)) {
                    BluetoothDevice dev = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE);
                    String savedMac = btManager != null ? btManager.getSavedMac() : "";
                    if (dev != null && dev.getAddress() != null) {
                        if (savedMac.isEmpty() || savedMac.equalsIgnoreCase(dev.getAddress())) {
                            dispatchNativeStatus("{\"event\":\"acl_wake\",\"mac\":" + JSONObject.quote(dev.getAddress()) + "}");
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }
    };

    @SuppressLint({"SetJavaScriptEnabled", "JavascriptInterface"})
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        btManager = new ObdBluetoothManager(this, this::dispatchNativeStatus);

        webView = new WebView(this);
        setContentView(webView);

        WebSettings ws = webView.getSettings();
        ws.setJavaScriptEnabled(true);
        ws.setDomStorageEnabled(true);
        ws.setDatabaseEnabled(true);
        ws.setAllowFileAccess(true);
        ws.setAllowContentAccess(true);
        ws.setMediaPlaybackRequiresUserGesture(false);
        ws.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
        ws.setCacheMode(WebSettings.LOAD_DEFAULT);

        webView.addJavascriptInterface(new PulseObdJsBridge(), "PulseOBDAndroid");

        webView.setWebViewClient(new WebViewClient() {
            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (uri != null && APP_HOST.equalsIgnoreCase(uri.getHost())) {
                    return serveBundledAsset(uri.getPath());
                }
                return super.shouldInterceptRequest(view, request);
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (uri == null) return false;
                String host = uri.getHost();
                if (host != null && APP_HOST.equalsIgnoreCase(host)) {
                    return false;
                }
                // Open external links (e.g., GitHub Releases / Drive) in Android's browser
                try {
                    startActivity(new Intent(Intent.ACTION_VIEW, uri));
                    return true;
                } catch (Throwable t) {
                    return false;
                }
            }
        });

        webView.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> filePathCallback, FileChooserParams params) {
                if (pendingFileCallback != null) {
                    pendingFileCallback.onReceiveValue(null);
                }
                pendingFileCallback = filePathCallback;
                pendingCameraImageUri = null;

                boolean wantsImages = false;
                if (params != null && params.getAcceptTypes() != null) {
                    for (String t : params.getAcceptTypes()) {
                        if (t != null && t.toLowerCase(Locale.US).contains("image")) {
                            wantsImages = true;
                            break;
                        }
                    }
                }

                Intent pickIntent = new Intent(Intent.ACTION_GET_CONTENT);
                pickIntent.addCategory(Intent.CATEGORY_OPENABLE);
                pickIntent.setType(wantsImages ? "image/*" : "*/*");
                if (params != null && params.getMode() == FileChooserParams.MODE_OPEN_MULTIPLE) {
                    pickIntent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
                }

                Intent chooser = Intent.createChooser(pickIntent, wantsImages ? "Upload or Capture Service Photo" : "Select File");
                if (wantsImages) {
                    Intent camIntent = createCameraCaptureIntent();
                    if (camIntent != null) {
                        chooser.putExtra(Intent.EXTRA_INITIAL_INTENTS, new Intent[] { camIntent });
                    }
                }
                try {
                    startActivityForResult(chooser, REQ_CODE_FILE_CHOOSER);
                    return true;
                } catch (Throwable t) {
                    pendingFileCallback = null;
                    return false;
                }
            }

            @Override
            public void onPermissionRequest(final PermissionRequest request) {
                runOnUiThread(() -> {
                    String[] resources = request.getResources();
                    boolean asksCamera = false;
                    if (resources != null) {
                        for (String r : resources) {
                            if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(r)) {
                                asksCamera = true;
                                break;
                            }
                        }
                    }
                    if (asksCamera && checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                        pendingWebPermissionRequest = request;
                        requestPermissions(new String[] { Manifest.permission.CAMERA }, REQ_CODE_CAMERA_WEB);
                    } else {
                        try {
                            request.grant(resources);
                        } catch (Throwable ignored) {}
                    }
                });
            }
        });

        ensureNotificationChannel();
        registerBluetoothReceivers();
        requestRequiredBluetoothPermissions();
        webView.loadUrl(START_URL);
    }

    private void ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
                if (nm != null) {
                    NotificationChannel ch = new NotificationChannel(
                            NOTIF_CHANNEL_ID,
                            "Maintenance & OBD Fix Alerts",
                            NotificationManager.IMPORTANCE_DEFAULT
                    );
                    ch.setDescription("Preemptive service reminders, mileage milestones, and OBD-II fault alerts from PulseOBD.");
                    nm.createNotificationChannel(ch);
                }
            } catch (Throwable ignored) {}
        }
    }

    private boolean hasNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED;
        }
        return true;
    }

    private WebResourceResponse serveBundledAsset(String rawPath) {
        String path = (rawPath == null || rawPath.isEmpty() || "/".equals(rawPath)) ? "index.html" : rawPath.replaceFirst("^/+", "");
        if ("PulseOBD_Studio.html".equalsIgnoreCase(path)) path = "index.html";
        if (path.contains("..")) return null;
        try {
            InputStream is = getAssets().open("www/" + path);
            String mime = guessMimeType(path);
            return new WebResourceResponse(mime, "UTF-8", is);
        } catch (Throwable t) {
            return null;
        }
    }

    private String guessMimeType(String path) {
        String lower = path.toLowerCase(Locale.US);
        if (lower.endsWith(".html") || lower.endsWith(".htm")) return "text/html";
        if (lower.endsWith(".js")) return "application/javascript";
        if (lower.endsWith(".json")) return "application/json";
        if (lower.endsWith(".css")) return "text/css";
        if (lower.endsWith(".png")) return "image/png";
        if (lower.endsWith(".svg")) return "image/svg+xml";
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".webp")) return "image/webp";
        return "application/octet-stream";
    }

    private Intent createCameraCaptureIntent() {
        try {
            if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                return null;
            }
            ContentValues cv = new ContentValues();
            cv.put(MediaStore.Images.Media.DISPLAY_NAME, "pulseobd_service_" + System.currentTimeMillis() + ".jpg");
            cv.put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg");
            Uri uri = getContentResolver().insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv);
            if (uri == null) return null;
            pendingCameraImageUri = uri;
            Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
            intent.putExtra(MediaStore.EXTRA_OUTPUT, uri);
            intent.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            return intent;
        } catch (Throwable t) {
            return null;
        }
    }

    private void registerBluetoothReceivers() {
        if (btReceiverRegistered) return;
        IntentFilter filter = new IntentFilter();
        filter.addAction(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction(BluetoothDevice.ACTION_ACL_CONNECTED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(btBroadcastReceiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            registerReceiver(btBroadcastReceiver, filter);
        }
        btReceiverRegistered = true;
    }

    private void requestRequiredBluetoothPermissions() {
        List<String> needed = new ArrayList<>();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.BLUETOOTH_CONNECT);
            }
            if (checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.BLUETOOTH_SCAN);
            }
        } else {
            if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.ACCESS_FINE_LOCATION);
            }
        }
        if (!needed.isEmpty()) {
            requestPermissions(needed.toArray(new String[0]), REQ_CODE_PERMISSIONS);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_CODE_PERMISSIONS) {
            dispatchNativeStatus("{\"event\":\"permissions_granted\"}");
        } else if (requestCode == REQ_CODE_NOTIFICATIONS) {
            boolean granted = grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            dispatchNativeStatus("{\"event\":\"notif_permission\",\"granted\":" + (granted ? "true" : "false") + "}");
        } else if (requestCode == REQ_CODE_CAMERA_WEB && pendingWebPermissionRequest != null) {
            PermissionRequest req = pendingWebPermissionRequest;
            pendingWebPermissionRequest = null;
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                try { req.grant(req.getResources()); } catch (Throwable ignored) {}
            } else {
                try { req.deny(); } catch (Throwable ignored) {}
            }
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != REQ_CODE_FILE_CHOOSER) return;
        ValueCallback<Uri[]> cb = pendingFileCallback;
        pendingFileCallback = null;
        if (cb == null) return;

        Uri[] results = null;
        if (resultCode == RESULT_OK) {
            if (data != null && data.getClipData() != null && data.getClipData().getItemCount() > 0) {
                int count = data.getClipData().getItemCount();
                results = new Uri[count];
                for (int i = 0; i < count; i++) {
                    results[i] = data.getClipData().getItemAt(i).getUri();
                }
            } else if (data != null && data.getData() != null) {
                results = new Uri[] { data.getData() };
            } else if (pendingCameraImageUri != null) {
                results = new Uri[] { pendingCameraImageUri };
            }
        } else if (pendingCameraImageUri != null) {
            try { getContentResolver().delete(pendingCameraImageUri, null, null); } catch (Throwable ignored) {}
        }
        pendingCameraImageUri = null;
        cb.onReceiveValue(results);
    }

    @Override
    public void onBackPressed() {
        if (webView != null) {
            webView.evaluateJavascript("window.__handleAndroidBack ? window.__handleAndroidBack() : 'exit'", value -> {
                if (value != null && value.contains("handled")) {
                    return;
                }
                MainActivity.super.onBackPressed();
            });
        } else {
            super.onBackPressed();
        }
    }

    @Override
    protected void onDestroy() {
        if (btReceiverRegistered) {
            try { unregisterReceiver(btBroadcastReceiver); } catch (Throwable ignored) {}
            btReceiverRegistered = false;
        }
        if (btManager != null) {
            btManager.shutdown();
        }
        if (webView != null) {
            webView.destroy();
        }
        super.onDestroy();
    }

    private void dispatchNativeStatus(final String jsonPayload) {
        runOnUiThread(() -> {
            if (webView == null) return;
            String js = "if(window.__onNativeObdStatus){window.__onNativeObdStatus(" + JSONObject.quote(jsonPayload) + ");}";
            webView.evaluateJavascript(js, null);
        });
    }

    private void dispatchNativeResponse(final String reqId, final boolean ok, final String payload) {
        runOnUiThread(() -> {
            if (webView == null) return;
            String js = "if(window.__onNativeObdResponse){window.__onNativeObdResponse("
                    + JSONObject.quote(reqId) + ","
                    + (ok ? "true" : "false") + ","
                    + JSONObject.quote(payload != null ? payload : "") + ");}";
            webView.evaluateJavascript(js, null);
        });
    }

    private class PulseObdJsBridge {
        @JavascriptInterface
        public String getAppInfoJson() {
            try {
                JSONObject obj = new JSONObject();
                obj.put("platform", "android-native");
                obj.put("versionName", "1.1.0");
                obj.put("sdkInt", Build.VERSION.SDK_INT);
                obj.put("supportsClassicSpp", true);
                obj.put("supportsBleGatt", true);
                obj.put("supportsNativeNotifications", true);
                obj.put("readOnlyFirewall", true);
                return obj.toString();
            } catch (Throwable t) {
                return "{\"platform\":\"android-native\"}";
            }
        }

        @JavascriptInterface
        public String getNotificationPermissionState() {
            return hasNotificationPermission() ? "granted" : "prompt";
        }

        @JavascriptInterface
        public void requestNotificationPermission() {
            runOnUiThread(() -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(new String[] { Manifest.permission.POST_NOTIFICATIONS }, REQ_CODE_NOTIFICATIONS);
                        return;
                    }
                }
                dispatchNativeStatus("{\"event\":\"notif_permission\",\"granted\":true}");
            });
        }

        @JavascriptInterface
        public boolean showNativeNotification(final String tag, final String title, final String body, final String severity) {
            if (!hasNotificationPermission()) return false;
            try {
                ensureNotificationChannel();
                NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
                if (nm == null) return false;
                Intent launch = new Intent(MainActivity.this, MainActivity.class);
                launch.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
                int piFlags = PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0);
                PendingIntent pi = PendingIntent.getActivity(MainActivity.this, 0, launch, piFlags);
                String safeTitle = (title != null && !title.trim().isEmpty()) ? title.trim() : "PulseOBD Maintenance Alert";
                String safeBody = (body != null) ? body.trim() : "";
                Notification.Builder b = (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                        ? new Notification.Builder(MainActivity.this, NOTIF_CHANNEL_ID)
                        : new Notification.Builder(MainActivity.this);
                b.setSmallIcon(R.mipmap.ic_launcher)
                 .setContentTitle(safeTitle)
                 .setContentText(safeBody)
                 .setStyle(new Notification.BigTextStyle().bigText(safeBody))
                 .setContentIntent(pi)
                 .setAutoCancel(true);
                int notifId = (tag != null && !tag.isEmpty()) ? (tag.hashCode() & 0x7fffffff) : (int) (System.currentTimeMillis() & 0x7fffffff);
                nm.notify(notifId, b.build());
                return true;
            } catch (Throwable ignored) {
                return false;
            }
        }

        @JavascriptInterface
        public String getBondedDevicesJson() {
            return btManager != null ? btManager.getBondedDevicesJson() : "[]";
        }

        @JavascriptInterface
        public String getSavedDeviceJson() {
            return btManager != null ? btManager.getSavedDeviceJson() : "";
        }

        @JavascriptInterface
        public void connectObdAsync(String reqId, String mac, String name, String transport) {
            if (btManager == null) {
                dispatchNativeResponse(reqId, false, "Bluetooth manager unavailable");
                return;
            }
            btManager.connectAsync(mac, name, transport, (ok, res) -> dispatchNativeResponse(reqId, ok, res));
        }

        @JavascriptInterface
        public void sendObdCommandAsync(String reqId, String cmd, int timeoutMs) {
            if (btManager == null) {
                dispatchNativeResponse(reqId, false, "Bluetooth manager unavailable");
                return;
            }
            btManager.sendCommandAsync(cmd, timeoutMs, (ok, res) -> dispatchNativeResponse(reqId, ok, res));
        }

        @JavascriptInterface
        public void disconnectObd() {
            if (btManager != null) btManager.disconnectAsync();
        }

        @JavascriptInterface
        public void forgetSavedDevice() {
            if (btManager != null) btManager.forgetSavedDevice();
        }

        @JavascriptInterface
        public void setKeepScreenOn(final boolean keepOn) {
            runOnUiThread(() -> {
                if (keepOn) {
                    getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                } else {
                    getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                }
            });
        }

        @JavascriptInterface
        public void openBluetoothSettings() {
            runOnUiThread(() -> {
                try {
                    startActivity(new Intent(Settings.ACTION_BLUETOOTH_SETTINGS));
                } catch (Throwable ignored) {}
            });
        }

        @JavascriptInterface
        public void saveExportFile(final String filename, final String content) {
            final String safeName = (filename != null && !filename.trim().isEmpty())
                    ? filename.replaceAll("[^a-zA-Z0-9._-]", "_")
                    : ("pulseobd_export_" + System.currentTimeMillis() + ".json");
            final byte[] bytes = (content != null ? content : "").getBytes(StandardCharsets.UTF_8);
            final String mime = safeName.toLowerCase(Locale.US).endsWith(".csv") ? "text/csv" : "application/json";

            new Thread(() -> {
                boolean saved = false;
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        ContentValues values = new ContentValues();
                        values.put(MediaStore.Downloads.DISPLAY_NAME, safeName);
                        values.put(MediaStore.Downloads.MIME_TYPE, mime);
                        values.put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/PulseOBD");
                        Uri uri = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
                        if (uri != null) {
                            try (OutputStream os = getContentResolver().openOutputStream(uri)) {
                                if (os != null) {
                                    os.write(bytes);
                                    saved = true;
                                }
                            }
                        }
                    } else {
                        File dir = new File(getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "PulseOBD");
                        if (!dir.exists()) dir.mkdirs();
                        File f = new File(dir, safeName);
                        try (FileOutputStream fos = new FileOutputStream(f)) {
                            fos.write(bytes);
                            saved = true;
                        }
                    }
                } catch (Throwable ignored) {}
                final boolean ok = saved;
                runOnUiThread(() -> Toast.makeText(
                        MainActivity.this,
                        ok ? ("Saved to Downloads/PulseOBD/" + safeName) : ("Could not save " + safeName),
                        Toast.LENGTH_LONG
                ).show());
            }).start();
        }
    }
}
