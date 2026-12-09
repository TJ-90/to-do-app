package com.tj90.prioritytodo;

import android.animation.TimeInterpolator;
import android.graphics.Paint;
import android.graphics.Typeface;
import android.os.Build;
import android.util.DisplayMetrics;
import android.util.TypedValue;
import android.view.HapticFeedbackConstants;
import android.view.View;
import android.view.animation.PathInterpolator;
import android.widget.TextView;

/** Every type, radius, motion and haptic token the UI uses lives here. */
final class Design {
    private Design() { }

    /** Type scale: size in sp, weight (never above 700), letter spacing in em. */
    enum Type {
        DISPLAY(40, 700, -0.02f),
        LARGE_TITLE(32, 700, -0.02f),
        TITLE(22, 700, -0.015f),
        TITLE_SMALL(20, 700, -0.01f),
        HEADLINE(17, 600, -0.005f),
        BODY(16, 400, 0f),
        BODY_STRONG(16, 600, 0f),
        SUBHEAD(14, 500, 0f),
        SUBHEAD_STRONG(14, 600, 0f),
        FOOTNOTE(13, 400, 0f),
        FOOTNOTE_STRONG(13, 600, 0f),
        CAPTION(12, 500, 0f),
        CAPTION_STRONG(12, 600, 0f),
        KICKER(11, 700, 0.06f),
        BADGE(10, 700, 0f);

        final int sizeSp;
        final int weight;
        final float letterSpacing;

        Type(int sizeSp, int weight, float letterSpacing) {
            this.sizeSp = sizeSp;
            this.weight = weight;
            this.letterSpacing = letterSpacing;
        }

        Typeface typeface() {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                return Typeface.create(Typeface.SANS_SERIF, weight, false);
            }
            return Typeface.create(Typeface.SANS_SERIF,
                    weight >= 600 ? Typeface.BOLD : Typeface.NORMAL);
        }

        void apply(TextView view) {
            view.setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp);
            view.setTypeface(typeface());
            view.setLetterSpacing(letterSpacing);
        }

        void apply(Paint paint, DisplayMetrics metrics) {
            paint.setTextSize(TypedValue.applyDimension(
                    TypedValue.COMPLEX_UNIT_SP, sizeSp, metrics));
            paint.setTypeface(typeface());
            paint.setLetterSpacing(letterSpacing);
        }
    }

    static final class Radius {
        static final int SMALL = 8;
        static final int CONTROL = 12;
        static final int CARD = 20;
        static final int SHEET = 28;
        static final int PILL = 999;

        private Radius() { }
    }

    static final class Motion {
        static final int FAST = 160;
        static final int STANDARD = 260;
        static final int SLOW = 420;

        private static final float OMEGA = 12f;

        private static TimeInterpolator smooth;
        private static TimeInterpolator snappy;
        private static TimeInterpolator bouncy;
        private static TimeInterpolator easeOut;

        private Motion() { }

        /**
         * Unit step response of a damped spring: 0 at t=0, settled to 1 at t=1.
         * Pure math so a plain JVM test can check it.
         */
        static float springAt(float t, float dampingRatio) {
            if (t <= 0f) {
                return 0f;
            }
            if (t >= 1f) {
                return 1f;
            }
            double decay = Math.exp(-dampingRatio * OMEGA * t);
            if (dampingRatio >= 1f) {
                return (float) (1.0 - decay * (1.0 + OMEGA * t));
            }
            double damped = OMEGA * Math.sqrt(1.0 - dampingRatio * dampingRatio);
            double phase = damped * t;
            double ratio = dampingRatio * OMEGA / damped;
            return (float) (1.0 - decay * (Math.cos(phase) + ratio * Math.sin(phase)));
        }

        private static TimeInterpolator spring(float dampingRatio) {
            return t -> springAt(t, dampingRatio);
        }

        /** Damping 1.0, no overshoot: sheet, dock, re-sort, toast. */
        static synchronized TimeInterpolator smooth() {
            if (smooth == null) {
                smooth = spring(1f);
            }
            return smooth;
        }

        /** Damping 0.82, slight overshoot: press release, swipe settle, FAB. */
        static synchronized TimeInterpolator snappy() {
            if (snappy == null) {
                snappy = spring(0.82f);
            }
            return snappy;
        }

        /** Damping 0.6: completion ring pop, cheer chip. */
        static synchronized TimeInterpolator bouncy() {
            if (bouncy == null) {
                bouncy = spring(0.6f);
            }
            return bouncy;
        }

        /** Exits and fades. */
        static synchronized TimeInterpolator easeOut() {
            if (easeOut == null) {
                easeOut = new PathInterpolator(0.2f, 0f, 0f, 1f);
            }
            return easeOut;
        }
    }

    enum Haptic {
        TICK,
        THRESHOLD_ON,
        THRESHOLD_OFF,
        CONFIRM,
        SOFT,
        LONG_PRESS;

        void perform(View view) {
            if (view == null) {
                return;
            }
            view.performHapticFeedback(constant());
        }

        private int constant() {
            switch (this) {
                case CONFIRM:
                    return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                            ? HapticFeedbackConstants.CONFIRM
                            : HapticFeedbackConstants.CONTEXT_CLICK;
                case THRESHOLD_ON:
                    return Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE
                            ? HapticFeedbackConstants.GESTURE_THRESHOLD_ACTIVATE
                            : HapticFeedbackConstants.CLOCK_TICK;
                case THRESHOLD_OFF:
                    return Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE
                            ? HapticFeedbackConstants.GESTURE_THRESHOLD_DEACTIVATE
                            : HapticFeedbackConstants.CLOCK_TICK;
                case SOFT:
                    return HapticFeedbackConstants.CONTEXT_CLICK;
                case LONG_PRESS:
                    return HapticFeedbackConstants.LONG_PRESS;
                case TICK:
                default:
                    return HapticFeedbackConstants.CLOCK_TICK;
            }
        }
    }
}
