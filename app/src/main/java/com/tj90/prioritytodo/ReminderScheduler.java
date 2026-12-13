package com.tj90.prioritytodo;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.os.Build;

import java.util.TimeZone;

final class ReminderScheduler {
    private static final String ACTION_REMINDER = "com.tj90.prioritytodo.REMINDER";

    private ReminderScheduler() {
    }

    static void schedule(Context context, TodoTask task, boolean carryOver) {
        cancel(context, task);
        long fireAt = task.nextAlarmAt(System.currentTimeMillis(), carryOver, TimeZone.getDefault());
        if (fireAt <= 0) {
            return;
        }
        PendingIntent pendingIntent = reminderIntent(
                context, task, PendingIntent.FLAG_UPDATE_CURRENT, carryOver && task.carriesReminder());
        setAlarm(context, fireAt, pendingIntent);
    }

    /**
     * Rings a carried reminder again the next day, so it keeps firing daily even if the app
     * is never opened. The fired intent holds the original reminder's clock time.
     */
    static void rearmCarried(Context context, Intent fired) {
        long clock = fired.getLongExtra(ReminderReceiver.EXTRA_CARRY_CLOCK, 0);
        String id = fired.getStringExtra(ReminderReceiver.EXTRA_TASK_ID);
        if (clock <= 0 || id == null || !stillCarries(context, id)) {
            return;
        }
        Intent intent = new Intent(context, ReminderReceiver.class);
        intent.setAction(fired.getAction());
        intent.putExtras(fired);
        PendingIntent pendingIntent = PendingIntent.getBroadcast(
                context,
                id.hashCode(),
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );
        setAlarm(context, TodoTask.nextDailyAt(clock, System.currentTimeMillis(), TimeZone.getDefault()),
                pendingIntent);
    }

    /** The fired intent can outlive its task, so the saved task decides whether to ring again. */
    private static boolean stillCarries(Context context, String taskId) {
        for (TodoTask task : new TaskStore(context).load()) {
            if (taskId.equals(task.id)) {
                return task.carriesReminder();
            }
        }
        return false;
    }

    private static void setAlarm(Context context, long fireAt, PendingIntent pendingIntent) {
        AlarmManager alarmManager = (AlarmManager) context.getSystemService(Context.ALARM_SERVICE);
        if (alarmManager == null) {
            return;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (alarmManager.canScheduleExactAlarms()) {
                alarmManager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, fireAt, pendingIntent);
            } else {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, fireAt, pendingIntent);
            }
        } else {
            alarmManager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, fireAt, pendingIntent);
        }
    }

    static void cancel(Context context, TodoTask task) {
        AlarmManager alarmManager = (AlarmManager) context.getSystemService(Context.ALARM_SERVICE);
        if (alarmManager == null) {
            return;
        }
        PendingIntent pendingIntent = reminderIntent(context, task, PendingIntent.FLAG_UPDATE_CURRENT, false);
        alarmManager.cancel(pendingIntent);
        pendingIntent.cancel();
    }

    private static PendingIntent reminderIntent(
            Context context, TodoTask task, int flags, boolean carried) {
        Intent intent = new Intent(context, ReminderReceiver.class);
        intent.setAction(ACTION_REMINDER + "." + task.id);
        intent.putExtra(ReminderReceiver.EXTRA_TASK_ID, task.id);
        intent.putExtra(ReminderReceiver.EXTRA_TASK_TITLE, task.title);
        intent.putExtra(ReminderReceiver.EXTRA_TASK_SCORE, task.scoreLabel());
        if (carried) {
            intent.putExtra(ReminderReceiver.EXTRA_CARRY_CLOCK, task.reminderAt);
        }
        int requestCode = task.id.hashCode();
        return PendingIntent.getBroadcast(
                context,
                requestCode,
                intent,
                flags | PendingIntent.FLAG_IMMUTABLE
        );
    }
}
