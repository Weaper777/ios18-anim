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

import android.animation.ValueAnimator;
import android.view.Choreographer;
import android.view.View;
import android.view.ViewTreeObserver;
import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage.LoadPackageParam;

/**
 * Notificacion emergente (estilo Detallado) con la caida de iOS 18, sin desvanecido.
 *
 * Curva: resorte criticamente amortiguado ajustado cuadro por cuadro (60 fps) a un iPhone con
 * iOS 18 (error medio ~3 px sobre ~263 px de recorrido). Sin ensanchado: solo se mueve en Y.
 * Se mueve con el reloj de pantalla (Choreographer), asi que la duracion real es la indicada
 * aunque la escala de animaciones del sistema este cambiada.
 */
public class Main implements IXposedHookLoadPackage {
    private static final String TAG = "IOS18Anim: ";
    private static final String ROW =
            "com.android.systemui.statusbar.notification.row.ExpandableNotificationRow";
    private static final String ACT =
            "com.android.systemui.statusbar.notification.row.ActivatableNotificationView";
    private static final String EOV =
            "com.android.systemui.statusbar.notification.row.ExpandableOutlineView";
    private static final String EV =
            "com.android.systemui.statusbar.notification.row.ExpandableView";

    /** Duraciones reales (ms). Se pueden cambiar sin recompilar: ver Tuning.java. */
    private static long entryMs = 750L;
    private static long exitMs = 375L;
    /** Forma de la curva (s): la medida en iOS 18 (incluye la cola lenta final, ~0,75 s). */
    private static final double SHAPE_S = 0.75;
    private static final float FALLBACK_TRAVEL_PX = 450f;
    /** Margen para que la fila arranque totalmente fuera de la pantalla. */
    private static float extraPx = 25f;

    // x(t) = 1 - e^(-W t) (1 + (W - V0) t), t en segundos
    private static final double SPRING_W = 11.5;
    private static final double SPRING_V0 = 0.42;

    private static double spring(double t) {
        return 1.0 - Math.exp(-SPRING_W * t) * (1.0 + (SPRING_W - SPRING_V0) * t);
    }

    private static final double SPRING_END = spring(SHAPE_S);

    /** Progreso de la entrada (0..1) segun la fraccion de tiempo x (0..1). */
    private static float inCurve(float x) {
        if (x <= 0f) return 0f;
        if (x >= 1f) return 1f;
        return (float) (spring(x * SHAPE_S) / SPRING_END);
    }

    /** Salida: la curva de entrada al reves (arranca suave, termina rapido). La entrada es esta
     *  misma curva en sentido contrario, por eso las dos se ven iguales. */
    private static float outCurve(float x) {
        return 1f - inCurve(1f - x);
    }

    /** Reloj propio, sincronizado con la pantalla. */
    private abstract static class Runner implements Choreographer.FrameCallback {
        private final long durNs;
        private long t0 = -1L;
        private boolean cancelled;

        Runner(long ms) { durNs = ms * 1000000L; }

        abstract void step(float x);
        abstract void done();

        @Override
        public void doFrame(long frameTimeNanos) {
            if (cancelled) return;
            if (t0 < 0L) t0 = frameTimeNanos;
            float x = (frameTimeNanos - t0) / (float) durNs;
            if (x >= 1f) {
                step(1f);
                done();
                return;
            }
            step(x < 0f ? 0f : x);
            Choreographer.getInstance().postFrameCallback(this);
        }

        void start() { Choreographer.getInstance().postFrameCallback(this); }

        void cancel() {
            cancelled = true;
            Choreographer.getInstance().removeFrameCallback(this);
        }
    }

    // Estado (todo corre en el hilo principal de SystemUI)
    private static volatile View active;
    private static Runner runner;
    private static float offset;      // desplazamiento extra que sumamos al translationY
    private static float baseTY;      // translationY que SystemUI quiere para la fila
    private static float travel;      // distancia total en px
    private static boolean remeasure;
    private static boolean exiting;
    private static boolean releaseRequested;
    private static boolean blurSkipped;
    private static boolean bypass;
    private static View linger;
    private static float lingerTY;
    private static boolean hidden;        // fila ya fuera de pantalla: mantenerla invisible
    private static Integer pendingVis;    // visibilidad que SystemUI quiso poner durante la salida
    private static View pendingEnd;
    private static long startedAt;
    private static int logged;
    // Posicion de reposo del banner (se aprende de la ultima caida completa)
    private static float restTop = -1f;               // y en pantalla del borde superior
    private static float restTY = Float.NaN;          // translationY de reposo
    private static float nativeTY;                    // ultimo translationY que pidio SystemUI
    private static float entryProg;                   // progreso (0..1) de nuestra caida
    private static boolean freezeOn = true;   // congelar la altura del banner durante la salida
    private static int frozenH;               // altura visible que se mantiene durante la salida
    /** Ultima altura visible conocida de cada fila (la de antes de que SystemUI la contraiga). */
    private static final java.util.WeakHashMap<View, Integer> LAST_H =
            new java.util.WeakHashMap<View, Integer>();
    private static final java.util.HashSet<String> FORCED_SEEN = new java.util.HashSet<String>();

    /** Duracion que hay que pedir a un animador del sistema para que dure ms reales. */
    private static long scaled(long ms) {
        float s = ValueAnimator.getDurationScale();
        return s > 0f ? (long) (ms / s) : ms;
    }

    /** Recorrido deterministico: alto + posicion de reposo + margen (no depende de donde este la
     *  fila justo al empezar, que variaba entre 273 y 542 px y hacia que naciera ya visible). */
    private static float travelFor(View row) {
        float h = row.getHeight();
        float top = restTop;
        if (top < 0f) {
            float d = 2.8125f;
            try { d = row.getContext().getResources().getDisplayMetrics().density; } catch (Throwable ignored) { }
            top = 43f * d;
        }
        return (h > 0f ? h + top : FALLBACK_TRAVEL_PX) + extraPx;
    }

    private static void learnRest(View row) {
        try {
            int[] l = new int[2];
            row.getLocationOnScreen(l);
            if (row.getHeight() > 0 && l[1] >= 0 && l[1] < 700) {
                restTop = l[1];
                restTY = nativeTY;
            }
        } catch (Throwable ignored) { }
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

    private static boolean isHeadsUp(Object row) {
        try {
            return Boolean.TRUE.equals(XposedHelpers.callMethod(row, "isHeadsUpState"));
        } catch (Throwable t) {
            return false;
        }
    }

    private static void loadTuning(View v) {
        try {
            android.content.Context c = v.getContext();
            entryMs = Tuning.entryMs(c);
            exitMs = Tuning.exitMs(c);
            extraPx = Tuning.extraPx(c);
            freezeOn = Tuning.freeze(c);
        } catch (Throwable ignored) { }
    }

    /** Fila que sigue siendo una notificacion emergente en pantalla (no saliendo): conserva el blur. */
    private static boolean keepBlur(Object o) {
        if (!(o instanceof View) || exiting) return false;
        View v = (View) o;
        if (v.getParent() == null) return false;
        if (isHeadsUp(o)) return true;
        try { return Boolean.TRUE.equals(XposedHelpers.callMethod(o, "isPinned")); }
        catch (Throwable t) { return false; }
    }

    private static void hideRow(View row) {
        hidden = true;
        try { row.setAlpha(0f); } catch (Throwable ignored) { }
    }

    private static void applyPendingVisibility(View r) {
        Integer v = pendingVis;
        pendingVis = null;
        if (v != null) {
            try { r.setVisibility(v.intValue()); } catch (Throwable ignored) { }
        }
    }

    private static void stop() {
        Runner old = runner;
        runner = null;
        if (old != null) old.cancel();
        View r = active;
        if (r != null) {
            active = null;
            exiting = false;
            releaseRequested = false;
            offset = 0f;
            hidden = false;
            frozenH = 0;
            r.setTranslationY(baseTY);
            applyPendingVisibility(r);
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
    private static void releaseNow(View row) {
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
        if (active == row && exiting && runner == null) {
            // la fila queda invisible y fuera de pantalla un rato (evita que reaparezca encogida)
            linger = row;
            lingerTY = baseTY + offset;
            try { row.setAlpha(0f); row.setTranslationY(lingerTY); } catch (Throwable ignored) { }
            final View lr = row;
            try {
                lr.postDelayed(new Runnable() {
                    @Override public void run() {
                        if (linger == lr) {
                            linger = null;
                            try { lr.setAlpha(1f); lr.setTranslationY(baseTY); } catch (Throwable ignored) { }
                        }
                    }
                }, 1500L);
            } catch (Throwable ignored) { }
            active = null;
            exiting = false;
            releaseRequested = false;
            offset = 0f;
            hidden = false;
            frozenH = 0;
            applyPendingVisibility(row);
        }
    }

    /** SystemUI termino de quitar la fila: soltarla cuando acabe nuestra subida. */
    private static void release(View row) {
        if (runner != null && exiting) {
            releaseRequested = true;
        } else {
            releaseNow(row);
        }
    }

    private static void begin(final View row, String via) {
        try {
            loadTuning(row);
            if (linger == row) linger = null;
            long now = System.nanoTime();
            if (row == active && now - startedAt < 900000000L) return;
            stop();

            remeasure = true;
            exiting = false;
            travel = travelFor(row);
            baseTY = row.getTranslationY();
            nativeTY = baseTY;
            entryProg = 0f;
            startedAt = now;
            offset = -travel;
            hidden = false;
            pendingVis = null;
            active = row;
            row.setAlpha(1f);
            row.setTranslationY(baseTY);

            final Runner r = new Runner(entryMs) {
                @Override
                void step(float x) {
                    if (active != row || exiting) return;
                    if (remeasure && row.getHeight() > 0) {
                        travel = travelFor(row);
                        remeasure = false;
                    }
                    entryProg = inCurve(x);
                    offset = -(1f - entryProg) * travel;
                    row.setTranslationY(baseTY);
                }

                @Override
                void done() {
                    if (runner == this) {
                        learnRest(row);
                        stop();
                    }
                }
            };
            runner = r;

            // El reloj arranca en el primer cuadro que se dibuja
            final boolean[] started = {false};
            final Runnable go = new Runnable() {
                @Override
                public void run() {
                    if (!started[0] && runner == r && active == row) {
                        started[0] = true;
                        r.start();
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

    private static void beginExit(final View row) {
        try {
            if (row == active && exiting) return;
            loadTuning(row);
            float f0 = 0f;
            if (row == active) {
                // Se fue mientras todavia bajaba: continuar desde donde iba
                f0 = travel > 0f ? Math.max(0f, Math.min(1f, -offset / travel)) : 0f;
            } else {
                int[] loc = new int[2];
                row.getLocationOnScreen(loc);
                float h = row.getHeight();
                travel = (h > 0f ? loc[1] + h : FALLBACK_TRAVEL_PX) + extraPx;
                baseTY = row.getTranslationY();
            }
            Runner old = runner;
            runner = null;
            if (old != null) old.cancel();

            final float start = f0;
            if (freezeOn) {
                Integer lh = LAST_H.get(row);
                frozenH = lh != null && lh.intValue() > 0 ? lh.intValue() : row.getHeight();
            } else {
                frozenH = 0;
            }
            exiting = true;
            remeasure = false;
            releaseRequested = false;
            active = row;
            offset = -start * travel;
            row.setTranslationY(baseTY);

            final Runner r = new Runner(exitMs) {
                @Override
                void step(float x) {
                    if (active != row || !exiting) return;
                    offset = -(start + (1f - start) * outCurve(x)) * travel;
                    row.setTranslationY(baseTY);
                }

                @Override
                void done() {
                    if (runner != this) return;
                    runner = null;
                    finishPending(row);
                    hideRow(row);   // evita que la fila reaparezca un instante al soltarla
                    if (releaseRequested) {
                        releaseNow(row);
                    } else {
                        // Se queda fuera de pantalla hasta que SystemUI termine de quitarla
                        row.postDelayed(new Runnable() {
                            @Override
                            public void run() { releaseNow(row); }
                        }, 600L);
                    }
                }
            };
            runner = r;
            r.start();
            XposedBridge.log(TAG + "salida iniciada (desde " + (int) (start * 100) + "%)");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "error en la salida: " + t);
            try { stop(); } catch (Throwable ignored) { }
        }
    }

    private static void trace(String name, Object row) {
        if (logged < 60) {
            logged++;
            XposedBridge.log(TAG + "[diag] " + name + " headsUp=" + isHeadsUp(row));
        }
    }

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
                if (hidden && v == a && ar != null && ar.length >= 1 && ar[0] instanceof Float) {
                    ar[0] = Float.valueOf(0f);
                    return;
                }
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

    /** Registra la altura visible de la fila y, durante la salida, la mantiene fija. */
    private static XC_MethodHook heightHook() {
        return new XC_MethodHook() {
            @Override
            protected void beforeHookedMethod(MethodHookParam p) {
                Object[] ar = p.args;
                if (ar == null || ar.length < 1 || !(ar[0] instanceof Integer)
                        || !(p.thisObject instanceof View)) return;
                View v = (View) p.thisObject;
                boolean leaving = v == active && exiting;
                if (leaving) {
                    if (freezeOn && frozenH > 0) ar[0] = Integer.valueOf(frozenH);
                } else {
                    int h = ((Integer) ar[0]).intValue();
                    if (h > 0) LAST_H.put(v, Integer.valueOf(h));
                }
            }
        };
    }

    /** Durante la salida no se recorta por abajo (eso es lo que hace "encoger" el banner). */
    private static XC_MethodHook clipHook() {
        return new XC_MethodHook() {
            @Override
            protected void beforeHookedMethod(MethodHookParam p) {
                Object[] ar = p.args;
                if (!freezeOn || ar == null || ar.length < 1 || !(ar[0] instanceof Integer)) return;
                if (p.thisObject == active && exiting) ar[0] = Integer.valueOf(0);
            }
        };
    }

    private static void hookIfPresent(ClassLoader cl, String cls, String method, XC_MethodHook h) {
        try {
            Class<?> c = XposedHelpers.findClass(cls, cl);
            java.util.Set<?> set = XposedBridge.hookAllMethods(c, method, h);
            XposedBridge.log(TAG + "altura fija: " + cls.substring(cls.lastIndexOf('.') + 1) + "."
                    + method + " (" + (set == null ? 0 : set.size()) + ")");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "sin " + cls.substring(cls.lastIndexOf('.') + 1) + "." + method);
        }
    }

    @Override
    public void handleLoadPackage(LoadPackageParam lpp) throws Throwable {
        if (!"com.android.systemui".equals(lpp.packageName)) return;
        try {
            Class<?> row = XposedHelpers.findClass(ROW, lpp.classLoader);

            // 1) Entrada: la fila aparece como notificacion emergente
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

            // 2) Salida: performRemoveAnimation(duracion, retraso, direccion, esHeadsUp, ..., alTerminar, ...)
            XposedBridge.hookAllMethods(row, "performRemoveAnimation", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    if (a == null || a.length < 7 || !(p.thisObject instanceof View)) return;
                    final View r = (View) p.thisObject;
                    trace("performRemoveAnimation(headsUp=" + a[3] + ")", r);
                    if (Boolean.TRUE.equals(a[3]) || r == active) {
                        loadTuning(r);
                        a[0] = Long.valueOf(scaled(exitMs));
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

            // 2b) Salida alternativa: setHeadsUpAnimatingAway
            XposedBridge.hookAllMethods(row, "setHeadsUpAnimatingAway", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    Object[] a = p.args;
                    if (bypass || a == null || a.length < 1) return;
                    View r = (View) p.thisObject;
                    if (Boolean.FALSE.equals(a[0]) && r == active && exiting && runner != null) {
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

            // 3) Diagnostico (pocas lineas)
            String[] diag = {"onAppearAnimationSkipped", "onAppearAnimationFinished", "markHeadsUpSeen"};
            for (final String name : diag) {
                XposedBridge.hookAllMethods(row, name, new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam p) {
                        trace(name, p.thisObject);
                    }
                });
            }

            // 4) Mientras dura la animacion: sumar el desplazamiento y mantener todo opaco
            XposedBridge.hookAllMethods(View.class, "setTranslationY", new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam p) {
                    if (p.thisObject == active) {
                        if (!exiting) {
                            nativeTY = ((Float) p.args[0]).floatValue();
                            baseTY = nativeTY;
                            float b = nativeTY;
                            // Durante la caida se ignora el movimiento propio de SystemUI: se parte de
                            // la posicion de reposo aprendida y se acaba en la que pida SystemUI.
                            if (runner != null && !Float.isNaN(restTY)) {
                                b = restTY + (nativeTY - restTY) * entryProg;
                            }
                            p.args[0] = Float.valueOf(b + offset);
                        } else {
                            p.args[0] = Float.valueOf(baseTY + offset);
                        }
                    }
                }
            });
            XposedBridge.hookAllMethods(View.class, "setAlpha", forceArg("View.setAlpha"));
            XposedBridge.hookAllMethods(View.class, "setAlpha", new XC_MethodHook() {
                @Override protected void beforeHookedMethod(MethodHookParam p) {
                    if (linger != null && p.thisObject == linger && p.args.length >= 1
                            && p.args[0] instanceof Float) p.args[0] = Float.valueOf(0f);
                }
            });
            XposedBridge.hookAllMethods(View.class, "setTranslationY", new XC_MethodHook() {
                @Override protected void beforeHookedMethod(MethodHookParam p) {
                    if (linger != null && p.thisObject == linger && p.args.length >= 1
                            && p.args[0] instanceof Float) p.args[0] = Float.valueOf(lingerTY);
                }
            });

            // 5) Fondo borroso y alfa propios de One UI
            Class<?> act = XposedHelpers.findClass(ACT, lpp.classLoader);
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

            // 6) Durante la salida, SystemUI no puede ocultar ni cambiar la fila a mitad de camino
            for (Class<?> c : new Class<?>[] {act, row}) {
                XposedBridge.hookAllMethods(c, "setVisibility", new XC_MethodHook() {
                    @Override
                    protected void beforeHookedMethod(MethodHookParam p) {
                        if (active != null && p.thisObject == active && exiting
                                && p.args != null && p.args.length >= 1
                                && p.args[0] instanceof Integer
                                && ((Integer) p.args[0]).intValue() != 0) {
                            pendingVis = (Integer) p.args[0];
                            p.setResult(null);
                        }
                    }
                });
            }

            // 7) Salida sin contraer: la altura visible y el recorte inferior quedan fijos
            for (String cn : new String[] {ROW, ACT, EOV, EV}) {
                hookIfPresent(lpp.classLoader, cn, "setActualHeight", heightHook());
                hookIfPresent(lpp.classLoader, cn, "setClipBottomAmount", clipHook());
            }

            // 8) Botones de la notificacion (Responder, etc.): no perder el fondo borroso
            for (Class<?> c : new Class<?>[] {act, row}) {
                for (String m : new String[] {"updateBlurDrawableAlpha", "setBlurAlphaFromParent",
                        "setContentAlpha$1", "updateInsignificantAlpha"}) {
                    XposedBridge.hookAllMethods(c, m, new XC_MethodHook() {
                        @Override
                        protected void beforeHookedMethod(MethodHookParam p) {
                            if (p.thisObject == active || !keepBlur(p.thisObject)) return;
                            Object[] ar = p.args;
                            if (ar != null && ar.length >= 1 && ar[0] instanceof Float
                                    && ((Float) ar[0]).floatValue() < 1f) ar[0] = Float.valueOf(1f);
                        }
                    });
                }
                XposedBridge.hookAllMethods(c, "removeBlur", new XC_MethodHook() {
                    @Override
                    protected void beforeHookedMethod(MethodHookParam p) {
                        if (!bypass && p.thisObject != active && keepBlur(p.thisObject)) p.setResult(null);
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

cat > "$W/src/com/bayron/ios18anim/Tuning.java" <<'EOF'
package com.bayron.ios18anim;

import android.content.Context;
import android.provider.Settings;

/**
 * Ajustes opcionales sin recompilar. En Termux (con root):
 *   su -c "settings put global ios18anim_entry_ms 750"   (duracion de la caida, 150..2000)
 *   su -c "settings put global ios18anim_exit_ms 375"    (duracion de la salida, 100..2000)
 *   su -c "settings put global ios18anim_extra_px 25"    (margen fuera de pantalla, 0..200)
 *   su -c "settings put global ios18anim_freeze 1"       (1 = altura fija al salir, 0 = apagar)
 * Para volver a los valores por defecto: su -c "settings delete global <nombre>"
 */
final class Tuning {
    private Tuning() { }

    static long entryMs(Context c) { return get(c, "ios18anim_entry_ms", 750L, 150L, 2000L); }

    static long exitMs(Context c) { return get(c, "ios18anim_exit_ms", 375L, 100L, 2000L); }

    static float extraPx(Context c) { return (float) get(c, "ios18anim_extra_px", 25L, 0L, 200L); }

    /** 1 = mantener fija la altura del banner al salir (por defecto), 0 = desactivar. */
    static boolean freeze(Context c) { return get(c, "ios18anim_freeze", 1L, 0L, 1L) != 0L; }

    private static long get(Context c, String key, long def, long min, long max) {
        try {
            String v = Settings.Global.getString(c.getContentResolver(), key);
            if (v != null) {
                long n = Long.parseLong(v.trim());
                return Math.max(min, Math.min(max, n));
            }
        } catch (Throwable ignored) { }
        return def;
    }
}
EOF

# ---------- Manifest y recursos ----------
cat > "$W/AndroidManifest.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.bayron.ios18anim"
    android:versionCode="13"
    android:versionName="13.0">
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
  cat > "$W/astubs/android/animation/ValueAnimator.java" <<'EOF'
package android.animation;
public class ValueAnimator {
    public static float getDurationScale() { return 1f; }
}
EOF
  cat > "$W/astubs/android/view/Choreographer.java" <<'EOF'
package android.view;
public class Choreographer {
    public interface FrameCallback { void doFrame(long frameTimeNanos); }
    public static Choreographer getInstance() { return new Choreographer(); }
    public void postFrameCallback(FrameCallback c) {}
    public void removeFrameCallback(FrameCallback c) {}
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
  mkdir -p "$W/astubs/android/content/res" "$W/astubs/android/util" "$W/astubs/android/provider"
  cat > "$W/astubs/android/content/ContentResolver.java" <<'EOF'
package android.content;
public class ContentResolver { }
EOF
  cat > "$W/astubs/android/content/Context.java" <<'EOF'
package android.content;
public class Context {
    public ContentResolver getContentResolver() { return null; }
    public android.content.res.Resources getResources() { return null; }
}
EOF
  cat > "$W/astubs/android/content/res/Resources.java" <<'EOF'
package android.content.res;
public class Resources { public android.util.DisplayMetrics getDisplayMetrics() { return null; } }
EOF
  cat > "$W/astubs/android/util/DisplayMetrics.java" <<'EOF'
package android.util;
public class DisplayMetrics { public float density; }
EOF
  cat > "$W/astubs/android/provider/Settings.java" <<'EOF'
package android.provider;
public class Settings {
    public static class Global {
        public static String getString(android.content.ContentResolver r, String n) { return null; }
    }
}
EOF
  cat > "$W/astubs/android/view/View.java" <<'EOF'
package android.view;
public class View {
    public android.content.Context getContext() { return null; }
    public void setVisibility(int v) {}
    public void setPivotX(float v) {}
    public void setScaleX(float v) {}
    public int getWidth() { return 0; }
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
  javac --release 11 -d "$W/stubcls" $(find "$W/stubs" "$W/astubs" -name '*.java')
  javac --release 11 -cp "$W/stubcls" -d "$W/classes" $(find "$W/src" -name '*.java')
  echo "Sintaxis OK"
  exit 0
fi

# ---------- Compilacion real ----------
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
BT=$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)
JAR=$(ls -d "$SDK"/platforms/android-* | sort -V | tail -1)/android.jar

javac --release 11 -d "$W/stubcls" $(find "$W/stubs" -name '*.java')
javac --release 11 -cp "$JAR:$W/stubcls" -d "$W/classes" $(find "$W/src" -name '*.java')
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
