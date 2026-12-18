package net.dashboard.gamepad;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothHidDevice;
import android.bluetooth.BluetoothHidDeviceAppSdpSettings;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.Executors;

/**
 * On-screen SNES gamepad that presents itself as a Bluetooth KEYBOARD (HID profile).
 * The iPad (iOS 9) does not accept ordinary Bluetooth gamepads, but it does accept keyboards,
 * and RetroArch can be played with its default keyboard keys.
 */
public class MainActivity extends Activity {

    // HID keyboard codes (page 0x07)
    static final int K_RIGHT = 0x4F, K_LEFT = 0x50, K_DOWN = 0x51, K_UP = 0x52;
    static final int K_X = 0x1B, K_Z = 0x1D, K_A = 0x04, K_S = 0x16;
    static final int K_Q = 0x14, K_W = 0x1A, K_ENTER = 0x28;
    static final int MOD_RSHIFT = 0x20;   // Select = right Shift (modifier)
    static final int SELECT = -1;         // internal marker

    // Standard keyboard, report ID 1: modifiers, reserved, 6 keys
    static final byte[] DESCRIPTOR = {
        0x05, 0x01, 0x09, 0x06, (byte) 0xA1, 0x01, (byte) 0x85, 0x01,
        0x05, 0x07, 0x19, (byte) 0xE0, 0x29, (byte) 0xE7, 0x15, 0x00, 0x25, 0x01,
        0x75, 0x01, (byte) 0x95, 0x08, (byte) 0x81, 0x02,
        (byte) 0x95, 0x01, 0x75, 0x08, (byte) 0x81, 0x01,
        (byte) 0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, (byte) 0x91, 0x02,
        (byte) 0x95, 0x01, 0x75, 0x03, (byte) 0x91, 0x01,
        (byte) 0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65,
        0x05, 0x07, 0x19, 0x00, 0x29, 0x65, (byte) 0x81, 0x00,
        (byte) 0xC0
    };

    BluetoothAdapter adapter;
    BluetoothHidDevice hid;
    BluetoothDevice host;
    boolean registered;
    String status = "Starting…";
    final Handler ui = new Handler(Looper.getMainLooper());
    PadView pad;
    SharedPreferences prefs;
    Vibrator vib;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        prefs = getSharedPreferences("gamepad", MODE_PRIVATE);
        vib = (Vibrator) getSystemService(Context.VIBRATOR_SERVICE);
        pad = new PadView(this);
        setContentView(pad);
        hideBars();

        if (Build.VERSION.SDK_INT >= 31) {
            List<String> need = new ArrayList<>();
            for (String p : new String[]{Manifest.permission.BLUETOOTH_CONNECT,
                    Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_ADVERTISE}) {
                if (checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) need.add(p);
            }
            if (!need.isEmpty()) {
                requestPermissions(need.toArray(new String[0]), 1);
                setStatus("Allow Bluetooth to continue");
                return;
            }
        }
        startBt();
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] perms, int[] res) {
        for (int r : res) {
            if (r != PackageManager.PERMISSION_GRANTED) {
                setStatus("Bluetooth permission denied");
                return;
            }
        }
        startBt();
    }

    void hideBars() {
        pad.setSystemUiVisibility(View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
    }

    @Override
    public void onWindowFocusChanged(boolean f) {
        super.onWindowFocusChanged(f);
        if (f) hideBars();
    }

    void setStatus(final String s) {
        ui.post(new Runnable() { public void run() { status = s; pad.invalidate(); } });
    }

    void startBt() {
        BluetoothManager bm = (BluetoothManager) getSystemService(Context.BLUETOOTH_SERVICE);
        adapter = bm == null ? null : bm.getAdapter();
        if (adapter == null) { setStatus("No Bluetooth on this phone"); return; }
        if (!adapter.isEnabled()) {
            try { startActivityForResult(new Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE), 2); }
            catch (SecurityException e) { setStatus("Turn Bluetooth on"); }
            return;
        }
        boolean ok = adapter.getProfileProxy(this, new BluetoothProfile.ServiceListener() {
            @Override public void onServiceConnected(int profile, BluetoothProfile proxy) {
                hid = (BluetoothHidDevice) proxy;
                register();
            }
            @Override public void onServiceDisconnected(int profile) {
                hid = null; registered = false; host = null;
                setStatus("Bluetooth service lost");
            }
        }, BluetoothProfile.HID_DEVICE);
        if (!ok) setStatus("This phone cannot act as a Bluetooth keyboard (no HID profile)");
        else setStatus("Preparing the Bluetooth keyboard…");
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        if (req == 2) {
            if (adapter != null && adapter.isEnabled()) startBt();
            else setStatus("Bluetooth is off");
        }
    }

    void register() {
        BluetoothHidDeviceAppSdpSettings sdp = new BluetoothHidDeviceAppSdpSettings(
                "iPad Gamepad", "SNES gamepad (keyboard)", "Home",
                BluetoothHidDevice.SUBCLASS1_KEYBOARD, DESCRIPTOR);
        try {
            boolean ok = hid.registerApp(sdp, null, null, Executors.newSingleThreadExecutor(),
                new BluetoothHidDevice.Callback() {
                    @Override public void onAppStatusChanged(BluetoothDevice dev, boolean reg) {
                        registered = reg;
                        if (!reg) { setStatus("Bluetooth keyboard stopped"); return; }
                        setStatus("Ready. Tap \"Visible\", then add \"iPad Gamepad\" in the iPad's Settings > Bluetooth");
                        reconnectLast();
                    }
                    @Override public void onConnectionStateChanged(BluetoothDevice dev, int state) {
                        if (state == BluetoothProfile.STATE_CONNECTED) {
                            host = dev;
                            prefs.edit().putString("last", dev.getAddress()).apply();
                            setStatus("Connected to " + nameOf(dev));
                            startSender();
                        } else if (state == BluetoothProfile.STATE_CONNECTING) {
                            setStatus("Connecting to " + nameOf(dev) + "…");
                        } else if (state == BluetoothProfile.STATE_DISCONNECTED) {
                            if (dev.equals(host)) host = null;
                            setStatus("Disconnected. Tap \"Connect\" or reopen Settings > Bluetooth on the iPad");
                        }
                    }
                    @Override public void onGetReport(BluetoothDevice d, byte type, byte id, int size) {
                        try { hid.replyReport(d, type, id, new byte[8]); } catch (SecurityException e) { }
                    }
                    @Override public void onSetReport(BluetoothDevice d, byte type, byte id, byte[] data) {
                        try { hid.reportError(d, BluetoothHidDevice.ERROR_RSP_SUCCESS); } catch (SecurityException e) { }
                    }
                });
            if (!ok) setStatus("Could not start the Bluetooth keyboard (is another app using it?)");
        } catch (SecurityException e) {
            setStatus("Missing Bluetooth permission");
        }
    }

    String nameOf(BluetoothDevice d) {
        try { String n = d.getName(); return n == null ? d.getAddress() : n; }
        catch (SecurityException e) { return d.getAddress(); }
    }

    void reconnectLast() {
        String last = prefs.getString("last", null);
        if (last == null || hid == null) return;
        try { hid.connect(adapter.getRemoteDevice(last)); } catch (Exception e) { }
    }

    void makeVisible() {
        try {
            Intent i = new Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE);
            i.putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 300);
            startActivity(i);
            setStatus("Visible for 5 min: on the iPad, Settings > Bluetooth > \"" + adapterName() + "\"");
        } catch (Exception e) { setStatus("Could not make the phone visible"); }
    }

    String adapterName() {
        try { return adapter.getName(); } catch (SecurityException e) { return "this phone"; }
    }

    void chooseDevice() {
        if (hid == null || !registered) { setStatus("Bluetooth keyboard not ready yet"); return; }
        final List<BluetoothDevice> list = new ArrayList<>();
        try {
            Set<BluetoothDevice> bonded = adapter.getBondedDevices();
            if (bonded != null) list.addAll(bonded);
        } catch (SecurityException e) { }
        if (list.isEmpty()) { setStatus("No paired device: tap \"Visible\" first"); return; }
        final String[] names = new String[list.size()];
        for (int i = 0; i < list.size(); i++) names[i] = nameOf(list.get(i));
        new AlertDialog.Builder(this).setTitle("Connect to…")
            .setItems(names, new android.content.DialogInterface.OnClickListener() {
              public void onClick(android.content.DialogInterface d, int which) {
                try {
                    if (host != null) hid.disconnect(host);
                    hid.connect(list.get(which));
                    setStatus("Connecting to " + names[which] + "…");
                } catch (SecurityException e) { setStatus("Missing Bluetooth permission"); }
              }
            }).show();
    }

    // Reliable sending: a dedicated thread always sends the most recent WANTED state, and retries as long
    // as Android refuses (sendReport returns false when the Bluetooth stack is busy).
    // A release (empty report) is sent a second time to be safe: without it the iPad
    // thinks the key is still held and repeats it endlessly.
    final Object lock = new Object();
    byte[] wanted = new byte[8];
    int wantedSeq = 0;
    Thread sender;

    void sendKeys(List<Integer> keys) {
        byte[] r = new byte[8];
        int n = 2;
        for (int k : keys) {
            if (k == SELECT) r[0] |= MOD_RSHIFT;
            else if (n < 8) r[n++] = (byte) k;
        }
        synchronized (lock) {
            if (java.util.Arrays.equals(r, wanted)) return;
            wanted = r;
            wantedSeq++;
            lock.notifyAll();
        }
        startSender();
    }

    static boolean empty(byte[] r) {
        for (byte b : r) if (b != 0) return false;
        return true;
    }

    boolean trySend(byte[] r) {
        BluetoothHidDevice h = hid;
        BluetoothDevice d = host;
        if (h == null || d == null) return true;   // nothing to do until connected
        try { return h.sendReport(d, 1, r); } catch (Exception e) { return false; }
    }

    synchronized void startSender() {
        if (sender != null) return;
        sender = new Thread(new Runnable() {
            public void run() {
                // Sends the current state every 30 ms (and immediately on every change):
                // the link never falls asleep and a lost release is caught up within 30 ms.
                int doneSeq = -1;
                while (true) {
                    byte[] r; int seq;
                    synchronized (lock) {
                        if (wantedSeq == doneSeq) {
                            try { lock.wait(30); } catch (InterruptedException e) { return; }
                        }
                        r = wanted; seq = wantedSeq;
                    }
                    boolean ok = trySend(r);
                    for (int i = 0; !ok && i < 50; i++) {
                        try { Thread.sleep(3); } catch (InterruptedException e) { return; }
                        synchronized (lock) { if (wantedSeq != seq) break; }
                        ok = trySend(r);
                    }
                    if (ok) doneSeq = seq;
                }
            }
        }, "hid-sender");
        sender.setDaemon(true);
        sender.start();
    }

    void buzz() {
        if (vib == null) return;
        try { vib.vibrate(VibrationEffect.createOneShot(12, 80)); } catch (Exception e) { }
    }

    @Override
    protected void onPause() {
        super.onPause();
        // the app goes to the background: release everything so that no key stays held
        if (pad != null) { pad.pressed.clear(); pad.up = pad.down = pad.left = pad.right = false; }
        sendKeys(new ArrayList<Integer>());
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        try {
            if (hid != null) {
                trySend(new byte[8]);
                hid.unregisterApp();
                adapter.closeProfileProxy(BluetoothProfile.HID_DEVICE, hid);
            }
        } catch (Exception e) { }
    }

    // ---------------------------------------------------------------- drawing and touch

    static class Btn {
        String label; int key; float x, y, r; boolean round; int color;
        RectF rect;
        Btn(String l, int k, int c) { label = l; key = k; color = c; }
        boolean hit(float px, float py) {
            if (round) { float dx = px - x, dy = py - y; return dx * dx + dy * dy <= (r * 1.25f) * (r * 1.25f); }
            RectF h = new RectF(rect); h.inset(-r * 0.25f, -r * 0.25f); return h.contains(px, py);
        }
    }

    class PadView extends View {
        final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        final List<Btn> btns = new ArrayList<>();
        Btn bA, bB, bX, bY, bL, bR, bStart, bSelect, bVisible, bConnect;
        float dcx, dcy, dr;
        final List<Integer> pressed = new ArrayList<>();
        boolean up, down, left, right;

        PadView(Context c) {
            super(c);
            setBackgroundColor(Color.rgb(28, 28, 34));
            bA = new Btn("A", K_X, Color.rgb(200, 40, 40));
            bB = new Btn("B", K_Z, Color.rgb(220, 180, 20));
            bX = new Btn("X", K_S, Color.rgb(40, 80, 200));
            bY = new Btn("Y", K_A, Color.rgb(30, 150, 60));
            bL = new Btn("L", K_Q, Color.rgb(90, 90, 100));
            bR = new Btn("R", K_W, Color.rgb(90, 90, 100));
            bStart = new Btn("START", K_ENTER, Color.rgb(70, 70, 80));
            bSelect = new Btn("SELECT", SELECT, Color.rgb(70, 70, 80));
            bVisible = new Btn("Visible", 0, Color.rgb(40, 90, 140));
            bConnect = new Btn("Connect", 0, Color.rgb(40, 90, 140));
            btns.add(bA); btns.add(bB); btns.add(bX); btns.add(bY);
            btns.add(bL); btns.add(bR); btns.add(bStart); btns.add(bSelect);
        }

        @Override
        protected void onSizeChanged(int w, int h, int ow, int oh) {
            float m = Math.min(w, h);
            dr = m * 0.30f; dcx = w * 0.20f; dcy = h * 0.62f;
            float fr = m * 0.105f, cx = w * 0.80f, cy = h * 0.62f, off = m * 0.17f;
            place(bX, cx, cy - off, fr); place(bB, cx, cy + off, fr);
            place(bY, cx - off, cy, fr); place(bA, cx + off, cy, fr);
            float sh = m * 0.11f;
            bL.rect = new RectF(0, 0, w * 0.28f, sh); bL.r = sh / 2;
            bR.rect = new RectF(w * 0.72f, 0, w, sh); bR.r = sh / 2;
            float bw = w * 0.13f, bh = m * 0.09f, by = h * 0.86f;
            bSelect.rect = new RectF(w * 0.5f - bw - 12, by, w * 0.5f - 12, by + bh); bSelect.r = bh / 2;
            bStart.rect = new RectF(w * 0.5f + 12, by, w * 0.5f + bw + 12, by + bh); bStart.r = bh / 2;
            float tw = w * 0.15f, th = m * 0.085f, ty = h * 0.30f;
            bVisible.rect = new RectF(w * 0.5f - tw - 10, ty, w * 0.5f - 10, ty + th); bVisible.r = th / 2;
            bConnect.rect = new RectF(w * 0.5f + 10, ty, w * 0.5f + tw + 10, ty + th); bConnect.r = th / 2;
        }

        void place(Btn b, float x, float y, float r) { b.x = x; b.y = y; b.r = r; b.round = true; }

        @Override
        protected void onDraw(Canvas c) {
            float w = getWidth(), h = getHeight();
            // statut
            p.setColor(host != null ? Color.rgb(110, 220, 130) : Color.rgb(230, 190, 90));
            p.setTextSize(Math.min(w, h) * 0.045f);
            p.setTextAlign(Paint.Align.CENTER);
            drawWrapped(c, status, w / 2, h * 0.16f, w * 0.40f);
            // croix
            p.setColor(Color.rgb(55, 55, 62));
            c.drawCircle(dcx, dcy, dr, p);
            float arm = dr * 0.33f;
            p.setColor(Color.rgb(20, 20, 24));
            c.drawRoundRect(new RectF(dcx - arm, dcy - dr * 0.85f, dcx + arm, dcy + dr * 0.85f), 12, 12, p);
            c.drawRoundRect(new RectF(dcx - dr * 0.85f, dcy - arm, dcx + dr * 0.85f, dcy + arm), 12, 12, p);
            p.setColor(Color.rgb(120, 200, 255));
            float a2 = arm * 0.9f;
            if (up) c.drawRect(dcx - a2, dcy - dr * 0.8f, dcx + a2, dcy - arm, p);
            if (down) c.drawRect(dcx - a2, dcy + arm, dcx + a2, dcy + dr * 0.8f, p);
            if (left) c.drawRect(dcx - dr * 0.8f, dcy - a2, dcx - arm, dcy + a2, p);
            if (right) c.drawRect(dcx + arm, dcy - a2, dcx + dr * 0.8f, dcy + a2, p);
            // buttons
            for (Btn b : btns) drawBtn(c, b, pressed.contains(b.key));
            drawBtn(c, bVisible, false);
            drawBtn(c, bConnect, false);
        }

        void drawWrapped(Canvas c, String s, float x, float y, float maxW) {
            String[] words = s.split(" ");
            StringBuilder line = new StringBuilder();
            float lh = p.getTextSize() * 1.2f;
            for (String wd : words) {
                String t = line.length() == 0 ? wd : line + " " + wd;
                if (p.measureText(t) > maxW && line.length() > 0) {
                    c.drawText(line.toString(), x, y, p); y += lh; line = new StringBuilder(wd);
                } else line = new StringBuilder(t);
            }
            if (line.length() > 0) c.drawText(line.toString(), x, y, p);
        }

        void drawBtn(Canvas c, Btn b, boolean on) {
            p.setColor(on ? Color.WHITE : b.color);
            if (b.round) c.drawCircle(b.x, b.y, b.r, p);
            else c.drawRoundRect(b.rect, b.r, b.r, p);
            p.setColor(on ? Color.BLACK : Color.WHITE);
            p.setTextAlign(Paint.Align.CENTER);
            float ts = b.round ? b.r * 0.9f : b.r * 0.8f;
            p.setTextSize(ts);
            float cx = b.round ? b.x : b.rect.centerX(), cy = b.round ? b.y : b.rect.centerY();
            c.drawText(b.label, cx, cy + ts * 0.35f, p);
        }

        @Override
        public boolean onTouchEvent(MotionEvent e) {
            int act = e.getActionMasked();
            if (act == MotionEvent.ACTION_DOWN && e.getPointerCount() == 1) {
                if (bVisible.hit(e.getX(), e.getY())) { makeVisible(); return true; }
                if (bConnect.hit(e.getX(), e.getY())) { chooseDevice(); return true; }
            }
            List<Integer> keys = new ArrayList<>();
            boolean u = false, d = false, l = false, r = false;
            for (int i = 0; i < e.getPointerCount(); i++) {
                if ((act == MotionEvent.ACTION_POINTER_UP || act == MotionEvent.ACTION_UP)
                        && i == e.getActionIndex()) continue;
                if (act == MotionEvent.ACTION_CANCEL) continue;
                float x = e.getX(i), y = e.getY(i);
                float dx = x - dcx, dy = y - dcy;
                if (dx * dx + dy * dy <= (dr * 1.5f) * (dr * 1.5f)) {
                    float t = dr * 0.28f;
                    if (dy < -t) u = true;
                    if (dy > t) d = true;
                    if (dx < -t) l = true;
                    if (dx > t) r = true;
                    continue;
                }
                for (Btn b : btns) if (b.hit(x, y) && !keys.contains(b.key)) keys.add(b.key);
            }
            if (u) keys.add(K_UP);
            if (d) keys.add(K_DOWN);
            if (l) keys.add(K_LEFT);
            if (r) keys.add(K_RIGHT);
            boolean changed = !keys.equals(pressed) || u != up || d != down || l != left || r != right;
            if (changed) {
                boolean more = false;
                for (int k : keys) if (!pressed.contains(k)) more = true;
                if (more) buzz();
                pressed.clear(); pressed.addAll(keys);
                up = u; down = d; left = l; right = r;
                sendKeys(keys);
                invalidate();
            }
            return true;
        }
    }
}
