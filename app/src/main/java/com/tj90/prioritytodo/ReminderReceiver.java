package com.tj90.prioritytodo;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.drawable.Icon;
import android.os.Build;

import java.util.Calendar;

/**
 * Posts the reminder notification and is the only writer of its action buttons' changes: it saves
 * them to {@link TaskStore}, re-arms alarms, and tells a live {@link MainActivity} to reload.
 */
public final class ReminderReceiver extends BroadcastReceiver {
    static final String EXTRA_TASK_ID = "task_id";
    static final String EXTRA_TASK_TITLE = "task_title";
    static final String EXTRA_TASK_SCORE = "task_score";
    static final String EXTRA_CARRY_CLOCK = "carry_clock";
    static final String EXTRA_ACTION = "reminder_action";

    private static final String CHANNEL_ID = "task_reminders";
    private static final String ACTION_PREFIX = "com.tj90.prioritytodo.REMINDER_ACTION.";
    private static final String SHOW_SNOOZE_CHOICES = "snooze_choices";
    private static final String SNOOZE_LABEL = "Snooze";

    private static Runnable storeChangedListener;

    /** Main thread only. The live Activity registers to reload after this receiver writes. */
    static void setStoreChangedListener(Runnable listener) {
        storeChangedListener = listener;
    }

    static void clearStoreChangedListener(Runnable listener) {
        if (storeChangedListener == listener) {
            storeChangedListener = null;
        }
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        String actionKey = intent.getStringExtra(EXTRA_ACTION);
        if (actionKey == null) {
            ReminderScheduler.rearmCarried(context, intent);
            postReminder(context, intent, false);
        } else {
            handleAction(context, intent, actionKey);
        }
    }

    private void handleAction(Context context, Intent intent, String actionKey) {
        String id = intent.getStringExtra(EXTRA_TASK_ID);
        if (id == null) {
            return;
        }
        if (SHOW_SNOOZE_CHOICES.equals(actionKey)) {
            postReminder(context, intent, true);
            return;
        }
        ReminderAction action = ReminderAction.fromKey(actionKey);
        if (action != null) {
            apply(context, action, id);
        }
        dismissNotification(context, id);
    }

    /** Takes down a posted reminder whose buttons would act on a task that changed in the app. */
    static void dismissNotification(Context context, String taskId) {
        NotificationManager manager =
                (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager != null) {
            manager.cancel(taskId.hashCode());
        }
    }

    private static void apply(Context context, ReminderAction action, String taskId) {
        TaskStore store = new TaskStore(context);
        SyncState state = store.loadSyncState();
        ReminderAction.Change change = action.apply(state, taskId, Calendar.getInstance());
        if (change == null) {
            return;
        }
        store.saveSyncState(state);
        boolean carryOver = context.getSharedPreferences(MainActivity.UI_PREFS, Context.MODE_PRIVATE)
                .getBoolean(MainActivity.KEY_CARRY_OVER, false);
        ReminderScheduler.schedule(context, change.task, carryOver);
        if (change.successor != null) {
            ReminderScheduler.schedule(context, change.successor, carryOver);
        }
        if (storeChangedListener != null) {
            storeChangedListener.run();
        }
    }

    private static void postReminder(Context context, Intent intent, boolean snoozeChoices) {
        String id = intent.getStringExtra(EXTRA_TASK_ID);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) {
            return;
        }

        NotificationManager manager =
                (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager == null) {
            return;
        }
        createChannel(context, manager);

        String title = intent.getStringExtra(EXTRA_TASK_TITLE);
        String score = intent.getStringExtra(EXTRA_TASK_SCORE);
        if (title == null || title.trim().isEmpty()) {
            title = "Priority task";
        }
        if (score == null) {
            score = "0";
        }

        Intent openApp = new Intent(context, MainActivity.class);
        openApp.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent contentIntent = PendingIntent.getActivity(
                context,
                0,
                openApp,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );

        Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(context, CHANNEL_ID)
                : new Notification.Builder(context);

        builder.setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(title)
                .setContentText(snoozeChoices ? "Snooze until when?" : "Reminder due now.")
                .setContentIntent(contentIntent)
                .setAutoCancel(true)
                .setOnlyAlertOnce(snoozeChoices)
                .setPriority(Notification.PRIORITY_HIGH);
        if (id != null) {
            if (snoozeChoices) {
                for (ReminderAction action : new ReminderAction[] {
                        ReminderAction.LATER_TODAY, ReminderAction.TOMORROW, ReminderAction.WEEKEND}) {
                    addButton(context, builder, id, title, action.key, action.label);
                }
            } else {
                addButton(context, builder, id, title,
                        ReminderAction.COMPLETE.key, ReminderAction.COMPLETE.label);
                addButton(context, builder, id, title, SHOW_SNOOZE_CHOICES, SNOOZE_LABEL);
            }
        }

        manager.notify(id == null ? 0 : id.hashCode(), builder.build());
    }

    private static void addButton(Context context, Notification.Builder builder, String id,
                                  String title, String actionKey, String label) {
        Intent intent = new Intent(context, ReminderReceiver.class);
        intent.setAction(ACTION_PREFIX + actionKey + "." + id);
        intent.putExtra(EXTRA_TASK_ID, id);
        intent.putExtra(EXTRA_TASK_TITLE, title);
        intent.putExtra(EXTRA_ACTION, actionKey);
        PendingIntent pendingIntent = PendingIntent.getBroadcast(
                context,
                id.hashCode(),
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );
        builder.addAction(new Notification.Action.Builder(
                Icon.createWithResource(context, R.drawable.ic_notification), label, pendingIntent)
                .build());
    }

    static void createChannel(Context context, NotificationManager manager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return;
        }
        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.notification_channel_name),
                NotificationManager.IMPORTANCE_HIGH
        );
        channel.setDescription("Date and time reminders for priority tasks");
        manager.createNotificationChannel(channel);
    }

}
