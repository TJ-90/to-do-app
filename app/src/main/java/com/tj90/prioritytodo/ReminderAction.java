package com.tj90.prioritytodo;

import java.util.Calendar;

/** What a reminder notification button does to saved state. No Android types, so it is unit-tested. */
enum ReminderAction {
    COMPLETE("complete", "Mark completed", null),
    LATER_TODAY("later_today", "Later today", "Later today"),
    TOMORROW("tomorrow", "Tomorrow", "Tomorrow"),
    WEEKEND("weekend", "This weekend", "Weekend");

    final String key;
    final String label;
    /** The {@link TaskViews#reminderPreset} name this action moves the reminder to, null for COMPLETE. */
    final String preset;

    ReminderAction(String key, String label, String preset) {
        this.key = key;
        this.label = label;
        this.preset = preset;
    }

    static ReminderAction fromKey(String key) {
        for (ReminderAction action : values()) {
            if (action.key.equals(key)) {
                return action;
            }
        }
        return null;
    }

    /** The button text at {@code now}: "Later today" reads "Next evening" once 18:00 has passed. */
    String labelAt(Calendar now) {
        return preset == null ? label : TaskViews.presetLabel(now, preset, label);
    }

    /** The task that changed and the successor a recurring completion added, if any. */
    static final class Change {
        final TodoTask task;
        final TodoTask successor;

        Change(TodoTask task, TodoTask successor) {
            this.task = task;
            this.successor = successor;
        }
    }

    /**
     * Applies this action to {@code state} in place. Returns null, with state untouched, when the
     * task is missing or already completed, or the snooze would not move its reminder, so a
     * repeated tap converges on the first result.
     */
    Change apply(SyncState state, String taskId, Calendar now) {
        TodoTask task = find(state, taskId);
        if (task == null || task.completed) {
            return null;
        }
        long nowMillis = now.getTimeInMillis();
        if (preset == null) {
            long mutationTimestamp = state.nextMutationTimestamp(nowMillis);
            TodoTask successor = task.completeAndCreateNextOccurrence(nowMillis, mutationTimestamp);
            if (successor != null && find(state, successor.id) != null) {
                successor = null;
            }
            if (successor != null) {
                state.tasks.add(successor);
            }
            return new Change(task, successor);
        }
        long target = TaskViews.reminderPreset(now, preset).getTimeInMillis();
        if (task.reminderAt == target) {
            return null;
        }
        task.reminderAt = target;
        task.updatedAt = state.nextMutationTimestamp(nowMillis);
        return new Change(task, null);
    }

    private static TodoTask find(SyncState state, String taskId) {
        for (TodoTask task : state.tasks) {
            if (task.id.equals(taskId)) {
                return task;
            }
        }
        return null;
    }
}
