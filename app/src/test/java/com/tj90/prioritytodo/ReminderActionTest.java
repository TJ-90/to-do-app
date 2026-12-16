package com.tj90.prioritytodo;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Calendar;

public final class ReminderActionTest {
    private static Calendar at(int year, int month, int day, int hour) {
        Calendar calendar = Calendar.getInstance();
        calendar.clear();
        calendar.set(year, month, day, hour, 0, 0);
        return calendar;
    }

    /** Wednesday 15 Jan 2025, 10:00. */
    private static Calendar now() {
        return at(2025, Calendar.JANUARY, 15, 10);
    }

    private static TodoTask task(String id, long reminderAt, long updatedAt) {
        TodoTask task = new TodoTask();
        task.id = id;
        task.title = id;
        task.reminderAt = reminderAt;
        task.createdAt = updatedAt;
        task.updatedAt = updatedAt;
        return task;
    }

    private static SyncState stateOf(TodoTask... tasks) {
        return new SyncState(Arrays.asList(tasks), new ArrayList<>(), new ArrayList<>());
    }

    @Test
    public void completingOneOffTaskMarksItDoneWithoutSuccessor() {
        TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
        SyncState state = stateOf(task);

        ReminderAction.Change change = ReminderAction.COMPLETE.apply(state, "a", now());

        assertNotNull(change);
        assertTrue(task.completed);
        assertNull(change.successor);
        assertEquals(1, state.tasks.size());
        assertTrue(task.updatedAt > 5L);
    }

    @Test
    public void completingRecurringTaskAddsOneSuccessorFromTheLaterOfReminderAndNow() {
        TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
        task.reminderRepeatUnit = TodoTask.REPEAT_DAY;
        SyncState state = stateOf(task);

        ReminderAction.Change change = ReminderAction.COMPLETE.apply(state, "a", now());

        assertEquals("a:next", change.successor.id);
        assertEquals(at(2025, Calendar.JANUARY, 16, 10).getTimeInMillis(), change.successor.reminderAt);
        assertFalse(change.successor.completed);
        assertEquals(2, state.tasks.size());
        assertTrue(state.tasks.contains(change.successor));
    }

    @Test
    public void completingTwiceKeepsOneSuccessor() {
        TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
        task.reminderRepeatUnit = TodoTask.REPEAT_DAY;
        SyncState state = stateOf(task);

        ReminderAction.COMPLETE.apply(state, "a", now());
        long updatedAfterFirst = task.updatedAt;
        ReminderAction.Change second = ReminderAction.COMPLETE.apply(state, "a", now());

        assertNull(second);
        assertEquals(2, state.tasks.size());
        assertEquals(updatedAfterFirst, task.updatedAt);
    }

    @Test
    public void completingDoesNotAddASuccessorThatAlreadyExists() {
        TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
        task.reminderRepeatUnit = TodoTask.REPEAT_DAY;
        SyncState state = stateOf(task, task("a:next", 1L, 5L));

        ReminderAction.Change change = ReminderAction.COMPLETE.apply(state, "a", now());

        assertTrue(task.completed);
        assertNull(change.successor);
        assertEquals(2, state.tasks.size());
    }

    @Test
    public void snoozeMovesReminderToEachPresetAndNothingElse() {
        Object[][] cases = {
                {ReminderAction.LATER_TODAY, at(2025, Calendar.JANUARY, 15, 18)},
                {ReminderAction.TOMORROW, at(2025, Calendar.JANUARY, 16, 9)},
                {ReminderAction.WEEKEND, at(2025, Calendar.JANUARY, 18, 10)},
        };
        for (Object[] row : cases) {
            ReminderAction action = (ReminderAction) row[0];
            TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
            task.reminderRepeatUnit = TodoTask.REPEAT_WEEK;
            task.reminderRepeatEvery = 2;
            task.snoozed = true;
            SyncState state = stateOf(task);

            ReminderAction.Change change = action.apply(state, "a", now());

            assertNotNull(action.key, change);
            assertEquals(action.key, ((Calendar) row[1]).getTimeInMillis(), task.reminderAt);
            assertTrue(action.key, task.updatedAt > 5L);
            assertEquals(TodoTask.REPEAT_WEEK, task.reminderRepeatUnit);
            assertEquals(2, task.reminderRepeatEvery);
            assertTrue(task.snoozed);
            assertFalse(task.completed);
            assertEquals(1, state.tasks.size());
            assertNull(change.successor);
        }
    }

    @Test
    public void snoozeNewerThanEveryOtherEditEvenWhenClockIsBehind() {
        TodoTask task = task("a", 1L, 5L);
        long future = now().getTimeInMillis() + 10_000;
        SyncState state = stateOf(task, task("b", 0L, future));

        ReminderAction.TOMORROW.apply(state, "a", now());

        assertTrue(task.updatedAt > future);
    }

    @Test
    public void snoozingToTheSameMomentTwiceChangesNothingTheSecondTime() {
        TodoTask task = task("a", at(2025, Calendar.JANUARY, 15, 9).getTimeInMillis(), 5L);
        SyncState state = stateOf(task);

        ReminderAction.TOMORROW.apply(state, "a", now());
        long updatedAfterFirst = task.updatedAt;

        assertNull(ReminderAction.TOMORROW.apply(state, "a", now()));
        assertEquals(updatedAfterFirst, task.updatedAt);
    }

    @Test
    public void missingOrCompletedTaskChangesNothing() {
        TodoTask done = task("done", 7L, 5L);
        done.completed = true;
        SyncState state = stateOf(done);

        for (ReminderAction action : ReminderAction.values()) {
            assertNull(action.apply(state, "missing", now()));
            assertNull(action.apply(state, "done", now()));
            assertNull(action.apply(state, null, now()));
        }
        assertEquals(7L, done.reminderAt);
        assertEquals(5L, done.updatedAt);
        assertEquals(1, state.tasks.size());
    }

    @Test
    public void unknownKeyHasNoAction() {
        assertNull(ReminderAction.fromKey("explode"));
        assertNull(ReminderAction.fromKey(null));
        for (ReminderAction action : ReminderAction.values()) {
            assertEquals(action, ReminderAction.fromKey(action.key));
        }
    }

    @Test
    public void laterTodayButtonReadsNextEveningOnceTheEveningHasPassed() {
        assertEquals("Later today", ReminderAction.LATER_TODAY.labelAt(now()));
        assertEquals("Next evening",
                ReminderAction.LATER_TODAY.labelAt(at(2025, Calendar.JANUARY, 15, 19)));
        assertEquals("Tomorrow", ReminderAction.TOMORROW.labelAt(at(2025, Calendar.JANUARY, 15, 19)));
        assertEquals("This weekend", ReminderAction.WEEKEND.labelAt(now()));
        assertEquals("Mark completed", ReminderAction.COMPLETE.labelAt(now()));
    }
}
