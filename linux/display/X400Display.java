// Credit: the way a layer above One UI is made without system_server (a parentless SurfaceControl BLAST layer by reflection, a BLASTBufferQueue,
// and powering the panel through DisplayControl and setDisplayPowerMode)
// follows OneiOS's runtime/display/java/OneiOSDisplay.java (MIT), by Akshay CM (akshaynexus), Musicalista and contributors,
// https://github.com/Musicalista/OneiOS-A56. Written here, not copied. See x400/CREDITS.md.
// linux-x400: shows the frames a Linux guest writes into a shared file on a SurfaceControl layer above One UI.
// Run by app_process (display.sh); only surfaceflinger has to be running. Every android.* class is reached by
// reflection (the pattern of the OneOS fork's OneOSBootStatus and of OneiOS's display helper), so it builds with a JDK
// and d8 alone. The copy is native (jni.c). Usage: X400Display LIB FILE WIDTH HEIGHT [Z]
import java.lang.reflect.Method;

public final class X400Display {
    private static native int nRun(Object surface, String file, int width, int height);
    private static Class<?> SC, TX;

    private static void log(String s) { System.err.println("x400-display: " + s); }

    public static void main(String[] a) {
        int code;
        try { code = run(a); } catch (Throwable t) { t.printStackTrace(System.err); code = 5; }
        System.err.flush();
        System.exit(code);
    }

    private static int run(String[] a) throws Exception {
        if (a.length < 4) { log("usage: X400Display LIB FILE WIDTH HEIGHT [Z|--power]"); return 2; }
        boolean power = false;
        for (String x : a) if (x.equals("--power")) power = true;
        System.load(a[0]);
        String file = a[1];
        int w = Integer.parseInt(a[2]), h = Integer.parseInt(a[3]);
        int z = a.length > 4 && !a[4].equals("--power") ? Integer.parseInt(a[4]) : Integer.MAX_VALUE - 2;
        SC = Class.forName("android.view.SurfaceControl");
        TX = Class.forName("android.view.SurfaceControl$Transaction");
        Object tx = TX.getConstructor().newInstance();
        // With One UI's framework stopped nobody asks surfaceflinger to power the panel (POWER_MODE_NORMAL, 2), and the panel
        // stays dark though the layer is composed.
        if (power) powerOn();
        setProjection(w, h);
        float wantHz = Float.parseFloat(System.getenv().getOrDefault("X400_HZ", "90"));
        boolean hzAuto = System.getenv().containsKey("X400_HZ_AUTO");
        if (!hzAuto) lockRefresh(wantHz);
        if (power) startPowerWatcher(file, hzAuto ? 0f : wantHz);
        Object layer = null, queue = null, surface = null;
        int result;
        try {
            Object builder = Class.forName("android.view.SurfaceControl$Builder").getConstructor().newInstance();
            builder.getClass().getMethod("setName", String.class).invoke(builder, "x400 display");
            builder.getClass().getMethod("setBLASTLayer").invoke(builder);
            layer = builder.getClass().getMethod("build").invoke(builder);
            Class<?> blast = Class.forName("android.graphics.BLASTBufferQueue");
            try {
                queue = blast.getConstructor(String.class, SC, int.class, int.class, int.class).newInstance("x400 display", layer, w, h, 5);
            } catch (NoSuchMethodException changed) {
                queue = blast.getConstructor(String.class, boolean.class).newInstance("x400 display", false);
                blast.getMethod("update", SC, int.class, int.class, int.class).invoke(queue, layer, w, h, 5);
            }
            surface = queue.getClass().getMethod("createSurface").invoke(queue);
            if (!call(tx, "setLayer", new Class<?>[]{SC, int.class}, layer, z)) throw new IllegalStateException("setLayer is gone");
            call(tx, "setLayerStack", new Class<?>[]{SC, int.class}, layer, 0);
            if (!call(tx, "show", new Class<?>[]{SC}, layer)) call(tx, "setVisibility", new Class<?>[]{SC, boolean.class}, layer, true);
            call(tx, "setPosition", new Class<?>[]{SC, float.class, float.class}, layer, 0f, 0f);
            call(tx, "setOpaque", new Class<?>[]{SC, boolean.class}, layer, true);
            call(tx, "apply", new Class<?>[]{});
            log("layer up " + w + "x" + h + " z=" + z);
            result = nRun(surface, file, w, h);
        } finally {
            if (layer != null && !call(tx, "remove", new Class<?>[]{SC}, layer)) call(tx, "hide", new Class<?>[]{SC}, layer);
            call(tx, "apply", new Class<?>[]{});
            if (surface != null) quiet(surface, "release");
            if (queue != null) quiet(queue, "destroy");
            log("layer removed");
        }
        return result < 0 ? 4 : 0;
    }

    private static Object displayToken() throws Exception {
        try {
            String jars = System.getenv("SYSTEMSERVERCLASSPATH");
            if (jars == null || jars.isEmpty()) jars = "/system/framework/services.jar";
            ClassLoader loader = (ClassLoader) Class.forName("dalvik.system.PathClassLoader")
                .getConstructor(String.class, ClassLoader.class).newInstance(jars, ClassLoader.getSystemClassLoader());
            Class<?> control = loader.loadClass("com.android.server.display.DisplayControl");
            Method load = Runtime.class.getDeclaredMethod("loadLibrary0", Class.class, String.class);
            load.setAccessible(true);
            load.invoke(Runtime.getRuntime(), control, "android_servers");
            long[] ids = (long[]) control.getMethod("getPhysicalDisplayIds").invoke(null);
            return control.getMethod("getPhysicalDisplayToken", long.class).invoke(null, ids[0]);
        } catch (Throwable older) {
            long[] ids = (long[]) SC.getMethod("getPhysicalDisplayIds").invoke(null);
            return SC.getMethod("getPhysicalDisplayToken", long.class).invoke(null, ids[0]);
        }
    }

    private static void setPowerMode(int mode) {
        try {
            SC.getMethod("setDisplayPowerMode", Class.forName("android.os.IBinder"), int.class).invoke(null, displayToken(), mode);
            log("panel power mode -> " + (mode == 0 ? "POWER_MODE_OFF" : "POWER_MODE_NORMAL"));
        } catch (Throwable refused) {
            log("setDisplayPowerMode(" + mode + ") refused (" + refused + ")");
        }
    }

    private static void powerOn() {
        setPowerMode(2);
    }

    // Watches <fb_dir>/power written by guest keys daemon: "0" = POWER_MODE_OFF (sleep), "2" = POWER_MODE_NORMAL (wake)
    private static void startPowerWatcher(final String fbFile, final float wantHz) {
        final java.io.File pf = new java.io.File(new java.io.File(fbFile).getParentFile(), "power");
        Thread t = new Thread(new Runnable() {
            public void run() {
                int cur = 2;
                while (true) {
                    try {
                        Thread.sleep(60);
                        if (!pf.exists()) continue;
                        java.io.FileInputStream fis = new java.io.FileInputStream(pf);
                        byte[] buf = new byte[8];
                        int n = fis.read(buf);
                        fis.close();
                        if (n <= 0) continue;
                        int want = (buf[0] == '0') ? 0 : 2;
                        if (want != cur) {
                            cur = want;
                            setPowerMode(want);
                            if (want == 2 && wantHz > 0f) lockRefresh(wantHz);
                        }
                    } catch (Throwable ignored) { }
                }
            }
        }, "x400-power");
        t.setDaemon(true);
        t.start();
    }

    // One UI's framework (stopped) is what normally gives the panel its landscape projection; our own surfaceflinger starts with the panel's native
    // portrait one (ROTATION_0, 1320x2112) and then this landscape layer (2112x1320) is shown squeezed and cut. Turn the display 90 like One UI has it.
    // Same call DisplayManagerService makes (setDisplayProjection(ROTATION_90, layerStackRect, displayRect)); needs only surfaceflinger.
    private static void setProjection(int w, int h) {
        try {
            Class<?> R = Class.forName("android.graphics.Rect");
            Object rect = R.getConstructor(int.class, int.class, int.class, int.class).newInstance(0, 0, w, h);
            Object token = displayToken();
            Object tx = TX.getConstructor().newInstance();
            Method m = null;
            try {
                m = TX.getMethod("setDisplayProjection", Class.forName("android.os.IBinder"), int.class, R, R);
                m.invoke(tx, token, 1 /* ROTATION_90 */, rect, rect);
            } catch (Throwable onTransaction) {
                m = SC.getMethod("setDisplayProjection", Class.forName("android.os.IBinder"), int.class, R, R);
                m.invoke(null, token, 1, rect, rect);
            }
            TX.getMethod("apply").invoke(tx);
            log("display projection ROTATION_90 " + w + "x" + h + " (via " + m.getDeclaringClass().getSimpleName() + ")");
        } catch (Throwable refused) {
            log("the display projection could not be set (" + refused + ")");
        }
    }

    // Without One UI's framework nobody votes for a refresh rate, and surfaceflinger's own idle/touch timers drop the panel to its 60 Hz mode every few seconds
    // (measured: 90 -> 60 -> 90 several times a minute while the desktop pushed 90 fps). Pin the panel's mode of this rate: defaultMode, both ranges [hz, hz], idle timer off.
    // Same call DisplayManagerService makes (SurfaceControl.setDesiredDisplayModeSpecs, by reflection). X400_HZ=<rate>, X400_HZ_AUTO=1 leaves the policy alone.
    private static void lockRefresh(float hz) {
        try {
            Class<?> RR = Class.forName("android.view.SurfaceControl$RefreshRateRange");
            Class<?> RRS = Class.forName("android.view.SurfaceControl$RefreshRateRanges");
            Class<?> IDL = Class.forName("android.view.SurfaceControl$IdleScreenRefreshRateConfig");
            Class<?> SPEC = Class.forName("android.view.SurfaceControl$DesiredDisplayModeSpecs");
            Object range = RR.getConstructor(float.class, float.class).newInstance(hz, hz);
            Object ranges = RRS.getConstructor(RR, RR).newInstance(range, range);
            Object idle = IDL.getConstructor(int.class).newInstance(0);
            Object token = displayToken();
            Object work = Class.forName("android.view.SurfaceControl$WorkDuration").getConstructor(long.class, long.class, long.class).newInstance(0L, 0L, 0L);
            Object spec = null;
            for (java.lang.reflect.Constructor<?> c : SPEC.getConstructors()) {
                Class<?>[] t = c.getParameterTypes();
                if (t.length == 7 && t[0].getName().equals("android.os.IBinder")) {
                    spec = c.newInstance(token, 0, false, ranges, ranges, idle, work);
                    break;
                }
            }
            if (spec == null) { log("refresh lock: no DesiredDisplayModeSpecs constructor of the expected shape"); return; }
            Object arr = java.lang.reflect.Array.newInstance(SPEC, 1);
            java.lang.reflect.Array.set(arr, 0, spec);
            Object ok = SC.getMethod("setDesiredDisplayModeSpecs", Class.forName("android.os.IBinder"), arr.getClass()).invoke(null, token, arr);
            log("refresh rate pinned to " + hz + " Hz (setDesiredDisplayModeSpecs: " + ok + ")");
        } catch (Throwable refused) {
            log("the refresh rate could not be pinned (" + refused + ")");
        }
    }

    private static boolean call(Object tx, String name, Class<?>[] types, Object... args) {
        try { TX.getMethod(name, types).invoke(tx, args); return true; } catch (Throwable missing) { return false; }
    }

    private static void quiet(Object o, String m) {
        try { o.getClass().getMethod(m).invoke(o); } catch (Throwable ignored) { }
    }
}
