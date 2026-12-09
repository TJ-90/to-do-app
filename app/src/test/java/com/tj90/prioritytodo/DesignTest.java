package com.tj90.prioritytodo;

import org.junit.Test;
import static org.junit.Assert.*;

public class DesignTest {
    private static final float[] DAMPINGS = {1f, 0.82f, 0.6f};

    @Test public void springStartsAtZeroAndSettlesAtOne() {
        for (float damping : DAMPINGS) {
            assertEquals(0f, Design.Motion.springAt(0f, damping), 0f);
            assertEquals(1f, Design.Motion.springAt(1f, damping), 0.002f);
            assertEquals(1f, Design.Motion.springAt(0.9999f, damping), 0.002f);
        }
    }

    @Test public void criticallyDampedSpringNeverOvershoots() {
        for (int i = 0; i <= 1000; i++) {
            float value = Design.Motion.springAt(i / 1000f, 1f);
            assertTrue("t=" + i / 1000f + " value=" + value, value <= 1f);
            assertTrue(value >= 0f);
        }
    }

    @Test public void bouncySpringOvershootsUnderTwelvePercent() {
        float peak = 0f;
        for (int i = 0; i <= 1000; i++) {
            peak = Math.max(peak, Design.Motion.springAt(i / 1000f, 0.6f));
        }
        assertTrue("peak=" + peak, peak > 1f);
        assertTrue("peak=" + peak, peak < 1.12f);
    }

    @Test public void snappySpringOvershootsLessThanBouncy() {
        float snappy = 0f;
        float bouncy = 0f;
        for (int i = 0; i <= 1000; i++) {
            snappy = Math.max(snappy, Design.Motion.springAt(i / 1000f, 0.82f));
            bouncy = Math.max(bouncy, Design.Motion.springAt(i / 1000f, 0.6f));
        }
        assertTrue(snappy < bouncy);
    }

    @Test public void noTypeStyleIsHeavierThanBold() {
        for (Design.Type type : Design.Type.values()) {
            assertTrue(type + " weight " + type.weight, type.weight <= 700);
        }
    }

    @Test public void typeScaleDescendsFromDisplayToBadge() {
        assertTrue(Design.Type.DISPLAY.sizeSp > Design.Type.LARGE_TITLE.sizeSp);
        assertTrue(Design.Type.LARGE_TITLE.sizeSp > Design.Type.TITLE.sizeSp);
        assertTrue(Design.Type.TITLE.sizeSp > Design.Type.HEADLINE.sizeSp);
        assertTrue(Design.Type.BODY.sizeSp > Design.Type.FOOTNOTE.sizeSp);
        assertTrue(Design.Type.KICKER.sizeSp > Design.Type.BADGE.sizeSp);
    }
}
