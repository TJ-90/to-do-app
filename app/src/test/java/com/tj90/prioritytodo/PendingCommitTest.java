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
        Runnable first = commits.begin(() -> ran.add("a"));
        commits.finish(first);
        commits.finish(first);
        commits.flush();
        assertEquals(Arrays.asList("a"), ran);
    }

    @Test public void flushRunsAnInterruptedCommitOnce() {
        PendingCommit commits = new PendingCommit();
        List<String> ran = new ArrayList<>();
        Runnable first = commits.begin(() -> ran.add("a"));
        commits.flush();
        commits.finish(first);
        assertEquals(Arrays.asList("a"), ran);
    }

    @Test public void beginningAnotherCommitFlushesThePreviousOneFirst() {
        PendingCommit commits = new PendingCommit();
        List<String> ran = new ArrayList<>();
        Runnable first = commits.begin(() -> ran.add("a"));
        Runnable second = commits.begin(() -> ran.add("b"));
        assertEquals(Arrays.asList("a"), ran);
        commits.finish(first);
        assertEquals("a stale animation end must not run b early", Arrays.asList("a"), ran);
        commits.finish(second);
        assertEquals(Arrays.asList("a", "b"), ran);
    }

    @Test public void flushWithNothingPendingIsANoOp() {
        new PendingCommit().flush();
    }
}
