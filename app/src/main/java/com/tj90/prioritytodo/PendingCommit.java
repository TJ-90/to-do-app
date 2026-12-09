package com.tj90.prioritytodo;

/**
 * Holds one data change that waits for its animation to finish. The change runs
 * exactly once: when the animation ends, when another commit starts, or when the
 * owner flushes it (pause, rebuild), so an interrupted animation never loses it.
 */
final class PendingCommit {
    private Runnable pending;

    /** Flush any earlier commit, then hold this one. Returns the handle for {@link #finish}. */
    Runnable begin(Runnable action) {
        flush();
        pending = action;
        return action;
    }

    /** Animation end: run the commit only if it is still the pending one. */
    void finish(Runnable commit) {
        if (pending == commit) {
            flush();
        }
    }

    void flush() {
        Runnable action = pending;
        pending = null;
        if (action != null) {
            action.run();
        }
    }
}
