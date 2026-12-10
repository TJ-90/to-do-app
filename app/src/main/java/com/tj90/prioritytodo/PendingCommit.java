package com.tj90.prioritytodo;

/**
 * Holds one data change that waits for its animation to finish. The change runs
 * exactly once: when the animation ends, when another commit starts, or when the
 * owner flushes it (pause, rebuild), so an interrupted animation never loses it.
 * While it waits it holds its task, so a second gesture on that task can stand down.
 */
final class PendingCommit {
    private Runnable pending;
    private String taskId;

    /** Flush any earlier commit, then hold this one. Returns the handle for {@link #finish}. */
    Runnable begin(String taskId, Runnable action) {
        flush();
        this.taskId = taskId;
        pending = action;
        return action;
    }

    /** True while a change to this task is waiting for its animation. */
    boolean holds(String taskId) {
        return pending != null && taskId.equals(this.taskId);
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
        taskId = null;
        if (action != null) {
            action.run();
        }
    }
}
