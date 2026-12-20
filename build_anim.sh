#!/usr/bin/env bash
# Compila IOS18Anim.apk (modulo LSPosed, solo animacion de notificacion emergente "Detallado").
set -euo pipefail
cd "$(dirname "$0")"
W=build_anim
rm -rf "$W"
mkdir -p "$W/src/com/bayron/ios18anim" "$W/stubs/de/robv/android/xposed/callbacks" \
         "$W/res/values" "$W/assets" "$W/classes" "$W/stubcls" "$W/compiled" "$W/dex"

# ---------- Stubs de la API de Xposed (solo para compilar; en el telefono se usa la real) ----------
cat > "$W/stubs/de/robv/android/xposed/IXposedHookLoadPackage.java" <<'EOF'
package de.robv.android.xposed;
import de.robv.android.xposed.callbacks.XC_LoadPackage;
public interface IXposedHookLoadPackage {
    void handleLoadPackage(XC_LoadPackage.LoadPackageParam lpparam) throws Throwable;
}
EOF
cat > "$W/stubs/de/robv/android/xposed/callbacks/XC_LoadPackage.java" <<'EOF'
package de.robv.android.xposed.callbacks;
public class XC_LoadPackage {
    public static class LoadPackageParam {
        public String packageName;
        public ClassLoader classLoader;
    }
}
EOF
cat > "$W/stubs/de/robv/android/xposed/XC_MethodHook.java" <<'EOF'
package de.robv.android.xposed;
public abstract class XC_MethodHook {
    public XC_MethodHook() {}
    protected void beforeHookedMethod(MethodHookParam param) throws Throwable {}
    protected void afterHookedMethod(MethodHookParam param) throws Throwable {}
    public static class MethodHookParam {
        public Object thisObject;
        public Object[] args;
        public void setResult(Object r) {}
    }
}
EOF
cat > "$W/stubs/de/robv/android/xposed/XposedBridge.java" <<'EOF'
package de.robv.android.xposed;
public final class XposedBridge {
    public static void log(String text) {}
    public static java.util.Set<Object> hookAllMethods(Class<?> c, String name, XC_MethodHook cb) { return null; }
}
EOF
cat > "$W/stubs/de/robv/android/xposed/XposedHelpers.java" <<'EOF'
package de.robv.android.xposed;
public final class XposedHelpers {
    public static Class<?> findClass(String name, ClassLoader cl) { return null; }
    public static Object callMethod(Object obj, String name, Object... args) { return null; }
}
EOF

# ---------- Codigo del modulo ----------
cat > "$W/src/com/bayron/ios18anim/Main.java" <<'EOF'
package com.bayron.ios18anim;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.TimeInterpolator;
import android.animation.ValueAnimator;
import android.view.View;
import android.view.ViewTreeObserver;
import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage.LoadPackageParam;

/**
 * Notificacion emergente (estilo Detallado): en vez del fundido en el lugar de One UI 9,
 * baja desde arriba de la pantalla sin transparencia, con la curva medida en un iPhone con iOS 18
 * (grabacion a 30 fps: ~610 ms, sin rebote, 90% del recorrido en ~310 ms).
 */
public class Main implements IXposedHookLoadPackage {
    private static final String TAG = "IOS18Anim: ";
    private static final String ROW =
            "com.android.systemui.statusbar.notification.row.ExpandableNotificationRow";

    // Curva medida: tiempo (ms) -> progreso (0..1)
    private static final float[] T = {0, 9, 42, 76, 109, 142, 176, 209, 242, 276,
            309, 342, 376, 409, 442, 476, 509, 542, 609};
    private static final float[] P = {0f, .034f, .16f, .314f, .463f, .583f, .691f, .771f, .834f,
            .88f, .914f, .937f, .954f, .971f, .977f, .983f, .989f, .994f, 1f};
    private static final long DURATION_MS = 610L;
    /** Salida: ~35% mas rapida que la entrada. */
    private static final long EXIT_MS = 400L;
    private static final float FALLBACK_TRAVEL_PX = 450f;
    /** Margen extra para que la fila arranque totalmente fuera de la pantalla. */
    private static final float EXTRA_PX = 48f;

    /** Salida = la curva de entrada al reves en el tiempo (arranca suave, termina rapido). */
    private static final TimeInterpolator IOS_OUT = new TimeInterpolator() {
        @Override
        public float getInterpolation(float x) {
            return 1f - IOS.getInterpolation(1f - x);
        }
    };

    private static final TimeInterpolator IOS = new TimeInterpolator() {
        @Override
        public float getInterpolation(float x) {
            if (x <= 0f) return 0f;
            if (x >= 1f) return 1f;
            float t = x * T[T.length - 1];
            for (int i = 1; i < T.length; i++) {
                if (t <= T[i]) {
                    float f = (t - T[i - 1]) / (T[i] - T[i - 1]);
                    return P[i - 1] + f * (P[i] - P[i - 1]);
                }
            }
            return 1f;
        }
    };

    // Estado de la animacion en curso (todo corre en el hilo principal de SystemUI)
    private static volatile View active;
    private static ValueAnimator anim;
    private static float offset;      // desplazamiento extra que sumamos al translationY
    private static float baseTY;      // translationY que SystemUI quiere para la fila
    private static float travel;      // distancia total de la caida en px
    private static boolean remeasure;
    private static boolean exiting;   // true mientras la fila sube de vuelta
    private static long startedAt;
    private static int logged;

    /** Compensa la escala de animaciones del sistema para que la duracion real sea la medida. */
    private static long scaled(long ms) {
        float s = ValueAnimator.getDurationScale();
        return s > 0f ? (long) (ms / s) : ms;
    }

    private static boolean isInside(View v, View root) {
        View cur = v;
        for (int i = 0; i < 14 && cur != null; i++) {
            if (cur == root) return true;
            Object par = cur.getParent();
            cur = par instanceof View ? (View) par : null;
        }
        return false;
    }

    private static final java.util.HashSet<String> ALPHA_SEEN = new java.util.HashSet<String>();
    private static View pendingEnd;   // setHeadsUpAnimatingAway(false) aplazado hasta terminar la salida
    private static boolean bypass;

    private static boolean blurSkipped;
    private static final java.util.HashSet<String> FORCED_SEEN = new java.util.HashSet<String>();

    /** Fuerza a 1 el primer argumento (alfa) mientras dura nuestra animacion. */
    private static XC_MethodHook forceArg(final String tag) {
        return new XC_MethodHook() {
            @Override
            protected void beforeHookedMethod(MethodHookParam p) {
                View a = active;
                if (a == null || !(p.thisObject instanceof View)) return;
                View v = (View) p.thisObject;
                if (v != a && !isInside(v, a)) return;
                Object[] ar = p.args;
                if (ar != null && ar.length >= 1 && ar[0] instanceof Float) {
                    float in = ((Float) ar[0]).floatValue();
                    if (in < 1f) {
                        if (FORCED_SEEN.size() < 25 && FORCED_SEEN.add(tag)) {
                            XposedBridge.log(TAG + "sin desvanecido: " + tag + " " + in + " -> 1");
                        }
                        ar[0] = Float.valueOf(1f);
                    }
                }
            }
        };
    }

    private static boolean isHeadsUp(Object row) {
        try {
            return Boolean.TRUE.equals(XposedHelpers.callMethod(row, "isHeadsUpState"));
        } catch (Throwable t) {
            return false;
        }
    }

    private static void stop() {
        ValueAnimator old = anim;
        anim = null;
        if (old != null) old.cancel();
        View r = active;
        if (r != null) {
            active = null;
            exiting = false;
            offset = 0f;
            r.setTranslationY(baseTY);
        }
    }

    private static void finishPending(View row) {
        if (pendingEnd == row) {
            pendingEnd = null;
            try {
                bypass = true;
                XposedHelpers.callMethod(row, "setHeadsUpAnimatingAway", Boolean.FALSE);
            } catch (Throwable t) {
                XposedBridge.log(TAG + "no se pudo cerrar la salida: " + t);
            } finally {
                bypass = false;
            }
        }
    }

    /** Suelta la fila sin moverla (la salida termino y SystemUI la oculta o la recoloca). */
    private static void release(View row) {
        finishPending(row);
        if (blurSkipped) {
            blurSkipped = false;
            try {
                bypass = true;
                XposedHelpers.callMethod(row, "removeBlur");
            } catch (Throwable t) {
                XposedBridge.log(TAG + "removeBlur: " + t);
            } finally {
                bypass = false;
            }
        }
        if (active == row && exiting) {
            active = null;
            exiting = false;
            offset = 0f;
        }
    }

    private static void beginExit(final View row) {
        try {
            if (row == active && exiting) return;
            float f0 = 0f;
            if (row == active && !exiting) {
                // Se fue mientras todavia bajaba: continuar desde donde iba
                f0 = travel > 0f ? Math.max(0f, Math.min(1f, -offset / travel)) : 0f;
            } else if (row != active) {
                int[] loc = new int[2];
                row.getLocationOnScreen(loc);
                float h = row.getHeight();
                travel = (h > 0f ? loc[1] + h : FALLBACK_TRAVEL_PX) + EXTRA_PX;
                baseTY = row.getTranslationY();
            }
            ValueAnimator old = anim;
            anim = null;
            if (old != null) old.cancel();

            final float start = f0;
            exiting = true;
            remeasure = false;
            active = row;
            offset = -start * travel;
            row.setTranslationY(baseTY);

            final ValueAnimator va = ValueAnimator.ofFloat(0f, 1f);
            va.setDuration(scaled(EXIT_MS));
            va.setInterpolator(IOS_OUT);
            va.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
                @Override
                public void onAnimationUpdate(ValueAnimator a) {
                    if (active != row || !exiting) return;
                    float p = ((Float) a.getAnimatedValue()).floatValue();
                    offset = -(start + (1f - start) * p) * travel;
                    row.setTranslationY(baseTY);
                }
            });
            va.addListener(new AnimatorListenerAdapter() {
                @Override
                public void onAnimationEnd(Animator x) {
                    if (anim != va) return;
                    anim = null;
                    finishPending(row);
                    // Se queda fuera de pantalla hasta que SystemUI termine de quitarla
                    row.postDelayed(new Runnable() {
                        @Override
                        public void run() { release(row); }
                    }, 600L);
                }
            });
            anim = va;
            va.start();
            XposedBridge.log(TAG + "salida iniciada (desde " + (int) (start * 100) + "%)");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "error en la salida: " + t);
            try { stop(); } catch (Throwable ignored) { }
        }
    }

    private static void begin(final View row, String via) {
        try {
            long now = System.nanoTime();
            if (row == active && now - startedAt < 900000000L) return;
            stop();

            int[] loc = new int[2];
            row.getLocationOnScreen(loc);
            float h = row.getHeight();
            remeasure = true;
            exiting = false;
            travel = (h > 0f ? loc[1] + h : FALLBACK_TRAVEL_PX) + EXTRA_PX;
            baseTY = row.getTranslationY();
            startedAt = now;
            offset = -travel;
            active = row;
            row.setTranslationY(baseTY);

            final ValueAnimator va = ValueAnimator.ofFloat(0f, 1f);
            va.setDuration(scaled(DURATION_MS));
            va.setInterpolator(IOS);
            va.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
                @Override
                public void onAnimationUpdate(ValueAnimator a) {
                    if (active != row) return;
                    if (remeasure && row.getHeight() > 0) {
                        int[] l = new int[2];
                        row.getLocationOnScreen(l);
                        travel = l[1] - offset + row.getHeight() + EXTRA_PX;
                        remeasure = false;
                    }
                    float p = ((Float) a.getAnimatedValue()).floatValue();
                    offset = -(1f - p) * travel;
                    row.setTranslationY(baseTY);
                }
            });
            va.addListener(new AnimatorListenerAdapter() {
                @Override
                public void onAnimationEnd(Animator x) {
                    if (anim == va) stop();
                }
            });
            anim = va;
            // El reloj arranca en el primer cuadro que se dibuja (antes la fila aun no se veia)
            final boolean[] started = {false};
            final Runnable go = new Runnable() {
                @Override
                public void run() {
                    if (!started[0] && anim == va && active == row) {
                        started[0] = true;
                        va.start();
                    }
                }
            };
            row.getViewTreeObserver().addOnPreDrawListener(new ViewTreeObserver.OnPreDrawListener() {
                @Override
                public boolean onPreDraw() {
                    ViewTreeObserver o = row.getViewTreeObserver();
                    if (o.isAlive()) o.removeOnPreDrawListener(this);
                    go.run();
                    return true;
                }
            });
            row.postDelayed(go, 160L);
            XposedBridge.log(TAG + "caida iniciada via " + via + " (recorrido " + (int) travel + " px)");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "error al iniciar: " + t);
            try { stop(); } catch (Throwable ignored) { }
        }
    }

    private static void trace(String name, Object row) {
        if (logged < 60) {
            logged++;
            XposedBridge.log(TAG + "[diag] " + name + " headsUp=" + isHeadsUp(row));
        }
    }

    @Override
    public void handleLoadPackage(LoadPackageParam lpp) throws Throwable {
        if (!"com.android.systemui".equals(lpp.packageName)) return;
        try {
            Class<?> row = XposedHelpers.findClass(ROW, lpp.classLoader);

            // 1) Disparadores: la fila aparece como notificacion emergente
            XposedBridge.hookAllMethods(row, "performAddAnimation", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    trace("performAddAnimation", p.thisObject);
                    if (a != null && a.length >= 3 && Boolean.TRUE.equals(a[2])) {
                        begin((View) p.thisObject, "performAddAnimation");
                    }
                }
            });
            XposedBridge.hookAllMethods(row, "onAppearAnimationStarted", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    trace("onAppearAnimationStarted(" + (a != null && a.length > 0 ? a[0] : "?") + ")",
                            p.thisObject);
                    if (a != null && a.length > 0 && Boolean.TRUE.equals(a[0])
                            && isHeadsUp(p.thisObject)) {
                        begin((View) p.thisObject, "onAppearAnimationStarted");
                    }
                }
            });

            // 1b) Salida: performRemoveAnimation(duracion, retraso, direccion, esHeadsUp, ..., alTerminar, ...)
            XposedBridge.hookAllMethods(row, "performRemoveAnimation", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    if (a == null || a.length < 7 || !(p.thisObject instanceof View)) return;
                    final View r = (View) p.thisObject;
                    trace("performRemoveAnimation(headsUp=" + a[3] + ")", r);
                    if (Boolean.TRUE.equals(a[3]) || r == active) {
                        a[0] = Long.valueOf(EXIT_MS);
                        a[1] = Long.valueOf(0L);
                        final Runnable orig = (Runnable) a[6];
                        a[6] = new Runnable() {
                            @Override
                            public void run() {
                                if (orig != null) orig.run();
                                release(r);
                            }
                        };
                        beginExit(r);
                    }
                }
            });

            // 1c) Salida alternativa: One UI puede quitar la notificacion con setHeadsUpAnimatingAway
            XposedBridge.hookAllMethods(row, "setHeadsUpAnimatingAway", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    if (bypass || a == null || a.length < 1) return;
                    View r = (View) p.thisObject;
                    if (Boolean.FALSE.equals(a[0]) && r == active && exiting && anim != null) {
                        pendingEnd = r;      // aplazar hasta que termine nuestra salida
                        p.setResult(null);
                    }
                }

                @Override
                protected void afterHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    if (bypass || a == null || a.length < 1) return;
                    trace("setHeadsUpAnimatingAway(" + a[0] + ")", p.thisObject);
                    if (Boolean.TRUE.equals(a[0])) beginExit((View) p.thisObject);
                }
            });

            // 2) Solo para diagnostico (se registran pocas lineas)
            String[] diag = {"onAppearAnimationSkipped", "onAppearAnimationFinished",
                    "markHeadsUpSeen"};
            for (final String name : diag) {
                XposedBridge.hookAllMethods(row, name, new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam p) {
                        trace(name, p.thisObject);
                    }
                });
            }

            // 3) Mientras dura la caida: sumar el desplazamiento y mantener opaca la fila
            XposedBridge.hookAllMethods(View.class, "setTranslationY", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    if (p.thisObject == active) {
                        if (!exiting) baseTY = ((Float) p.args[0]).floatValue();
                        p.args[0] = Float.valueOf(baseTY + offset);
                    }
                }
            });
            XposedBridge.hookAllMethods(View.class, "setAlpha", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    View a = active;
                    if (a == null || !(p.thisObject instanceof View)) return;
                    View v = (View) p.thisObject;
                    if (v == a || isInside(v, a)) {
                        float in = ((Float) p.args[0]).floatValue();
                        if (in < 1f) {
                            String n = v.getClass().getName();
                            if (ALPHA_SEEN.size() < 25 && ALPHA_SEEN.add(n)) {
                                XposedBridge.log(TAG + "sin desvanecido: " + n + " alpha " + in + " -> 1");
                            }
                            p.args[0] = Float.valueOf(1f);
                        }
                    }
                }
            });

            // 4) Fondo borroso y alfa propios de One UI (dibujan el fondo con su propio desvanecido)
            Class<?> act = XposedHelpers.findClass(
                    "com.android.systemui.statusbar.notification.row.ActivatableNotificationView",
                    lpp.classLoader);
            String[] setters = {"setAlpha", "updateBlurDrawableAlpha", "setBlurAlphaFromParent",
                    "setContentAlpha$1", "setContentAlpha", "updateInsignificantAlpha"};
            for (Class<?> c : new Class<?>[] {act, row}) {
                for (String m : setters) {
                    XposedBridge.hookAllMethods(c, m, forceArg(c.getSimpleName() + "." + m));
                }
                XposedBridge.hookAllMethods(c, "getAlphaResult", new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam p) {
                        if (active != null && p.thisObject == active) p.setResult(Float.valueOf(1f));
                    }
                });
                XposedBridge.hookAllMethods(c, "removeBlur", new XC_MethodHook() {
                    @Override
                    protected void beforeHookedMethod(MethodHookParam p) {
                        if (!bypass && active != null && p.thisObject == active) {
                            blurSkipped = true;
                            p.setResult(null);
                        }
                    }
                });
            }

            XposedBridge.log(TAG + "hooks instalados");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "fallo al instalar hooks: " + t);
        }
    }
}
EOF

# ---------- Manifest y recursos ----------
cat > "$W/AndroidManifest.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.bayron.ios18anim"
    android:versionCode="5"
    android:versionName="5.0">
    <application android:label="IOS18 Anim">
        <meta-data android:name="xposedmodule" android:value="true" />
        <meta-data android:name="xposeddescription"
            android:value="Animacion de la notificacion emergente (Detallado) estilo iOS 18" />
        <meta-data android:name="xposedminversion" android:value="82" />
        <meta-data android:name="xposedscope" android:resource="@array/xposed_scope" />
    </application>
</manifest>
EOF
cat > "$W/res/values/arrays.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string-array name="xposed_scope">
        <item>com.android.systemui</item>
    </string-array>
</resources>
EOF
echo "com.bayron.ios18anim.Main" > "$W/assets/xposed_init"

# ---------- Solo comprobar sintaxis (sin Android SDK) ----------
if [ -n "${CHECK_ONLY:-}" ]; then
  mkdir -p "$W/astubs/android/animation" "$W/astubs/android/view"
  cat > "$W/astubs/android/animation/TimeInterpolator.java" <<'EOF'
package android.animation;
public interface TimeInterpolator { float getInterpolation(float input); }
EOF
  cat > "$W/astubs/android/animation/Animator.java" <<'EOF'
package android.animation;
public abstract class Animator {
    public void cancel() {}
    public void start() {}
    public void addListener(AnimatorListener l) {}
    public interface AnimatorListener {
        void onAnimationStart(Animator a); void onAnimationEnd(Animator a);
        void onAnimationCancel(Animator a); void onAnimationRepeat(Animator a);
    }
}
EOF
  cat > "$W/astubs/android/animation/AnimatorListenerAdapter.java" <<'EOF'
package android.animation;
public abstract class AnimatorListenerAdapter implements Animator.AnimatorListener {
    public void onAnimationStart(Animator a) {} public void onAnimationEnd(Animator a) {}
    public void onAnimationCancel(Animator a) {} public void onAnimationRepeat(Animator a) {}
}
EOF
  cat > "$W/astubs/android/animation/ValueAnimator.java" <<'EOF'
package android.animation;
public class ValueAnimator extends Animator {
    public static ValueAnimator ofFloat(float... v) { return new ValueAnimator(); }
    public static float getDurationScale() { return 1f; }
    public ValueAnimator setDuration(long d) { return this; }
    public void setInterpolator(TimeInterpolator i) {}
    public Object getAnimatedValue() { return Float.valueOf(0f); }
    public void addUpdateListener(AnimatorUpdateListener l) {}
    public interface AnimatorUpdateListener { void onAnimationUpdate(ValueAnimator a); }
}
EOF
  cat > "$W/astubs/android/view/View.java" <<'EOF'
package android.view;
public class View {
    public void setTranslationY(float v) {}
    public float getTranslationY() { return 0f; }
    public void setAlpha(float v) {}
    public int getHeight() { return 0; }
    public void getLocationOnScreen(int[] l) {}
    public Object getParent() { return null; }
    public ViewTreeObserver getViewTreeObserver() { return new ViewTreeObserver(); }
    public boolean postDelayed(Runnable r, long d) { return true; }
}
EOF
  cat > "$W/astubs/android/view/ViewTreeObserver.java" <<'EOF'
package android.view;
public class ViewTreeObserver {
    public interface OnPreDrawListener { boolean onPreDraw(); }
    public void addOnPreDrawListener(OnPreDrawListener l) {}
    public void removeOnPreDrawListener(OnPreDrawListener l) {}
    public boolean isAlive() { return true; }
}
EOF
  javac --release 11 -d "$W/stubcls" $(find "$W/stubs" "$W/astubs" -name '*.java')
  javac --release 11 -cp "$W/stubcls" -d "$W/classes" "$W/src/com/bayron/ios18anim/Main.java"
  echo "Sintaxis OK"
  exit 0
fi

# ---------- Compilacion real ----------
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
BT=$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)
JAR=$(ls -d "$SDK"/platforms/android-* | sort -V | tail -1)/android.jar

javac --release 11 -d "$W/stubcls" $(find "$W/stubs" -name '*.java')
javac --release 11 -cp "$JAR:$W/stubcls" -d "$W/classes" "$W/src/com/bayron/ios18anim/Main.java"
"$BT/d8" --release --min-api 34 --lib "$JAR" --output "$W/dex" \
  $(find "$W/classes" -name '*.class' -path '*com/bayron/*')

"$BT/aapt2" compile --dir "$W/res" -o "$W/compiled"
"$BT/aapt2" link -o "$W/unsigned.apk" -I "$JAR" --manifest "$W/AndroidManifest.xml" \
  --min-sdk-version 34 --target-sdk-version 36 -A "$W/assets" "$W"/compiled/*.flat
zip -qj "$W/unsigned.apk" "$W/dex/classes.dex"
"$BT/zipalign" -f 4 "$W/unsigned.apk" "$W/aligned.apk"
keytool -genkeypair -keystore "$W/k.jks" -storepass android -keypass android -alias k \
  -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=ios18anim" >/dev/null 2>&1
"$BT/apksigner" sign --ks "$W/k.jks" --ks-pass pass:android --key-pass pass:android \
  --out IOS18Anim.apk "$W/aligned.apk"
echo "Listo: IOS18Anim.apk"
