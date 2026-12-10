package com.tj90.prioritytodo;

import org.junit.Test;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import static org.junit.Assert.*;

public class PendingCommitTest {
    @Test public void finishRunsTheCommitOnce() {
        PendingCommit commits = new PendingCommit();
        List<String> ran = new ArrayList<>();
        Runnable first = commits.begin("t1", () -> ran.add("a"));
        commits.finish(first);
        commits.finish(first);
        commits.flush();
        assertEquals(Arrays.asList("a"), ran);
    }

    @Test public void flushRunsAnInterruptedCommitOnce() {
        PendingCommit commits = new PendingCommit();
        List<String> ran = new ArrayList<>();
        Runnable first = commits.begin("t1", () -> ran.add("a"));
        commits.flush();
        commits.finish(first);
        assertEquals(Arrays.asList("a"), ran);
    }

    @Test public void beginningAnotherCommitFlushesThePreviousOneFirst() {
        PendingCommit commits = new PendingCommit();
        List<String> ran = new ArrayList<>();
        Runnable first = commits.begin("t1", () -> ran.add("a"));
        Runnable second = commits.begin("t1", () -> ran.add("b"));
        assertEquals(Arrays.asList("a"), ran);
        commits.finish(first);
        assertEquals("a stale animation end must not run b early", Arrays.asList("a"), ran);
        commits.finish(second);
        assertEquals(Arrays.asList("a", "b"), ran);
    }

    @Test public void holdsItsTaskOnlyWhileTheCommitWaits() {
        PendingCommit commits = new PendingCommit();
        assertFalse(commits.holds("t1"));
        Runnable later = commits.begin("t1", () -> { });
        assertTrue("a second gesture on t1 must see the change in flight", commits.holds("t1"));
        assertFalse(commits.holds("t2"));
        commits.finish(later);
        assertFalse(commits.holds("t1"));
    }

    @Test public void flushAndANewCommitBothReleaseTheHeldTask() {
        PendingCommit commits = new PendingCommit();
        commits.begin("t1", () -> { });
        commits.begin("t2", () -> { });
        assertFalse(commits.holds("t1"));
        assertTrue(commits.holds("t2"));
        commits.flush();
        assertFalse(commits.holds("t2"));
    }

    @Test public void theTaskIsAlreadyReleasedWhileItsCommitRuns() {
        PendingCommit commits = new PendingCommit();
        boolean[] heldDuringRun = {true};
        commits.begin("t1", () -> heldDuringRun[0] = commits.holds("t1"));
        commits.flush();
        assertFalse(heldDuringRun[0]);
    }

    @Test public void flushWithNothingPendingIsANoOp() {
        new PendingCommit().flush();
    }
}
