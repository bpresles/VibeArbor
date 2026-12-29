import { describe, expect, it } from "bun:test";
import {
  filterTasks,
  nextTaskStatus,
  summarizeBenchmark,
  type BoardTask,
} from "./metrics";

const SAMPLE_TASKS: BoardTask[] = [
  {
    id: "t-1",
    title: "Initialize local worktree & Vite HMR preview",
    branch: "feat/hmr-preview",
    status: "done",
    priority: "high",
    durationMs: 120,
    tokensSaved: 4200,
  },
  {
    id: "t-2",
    title: "Compress git log output with RTK filter",
    branch: "feat/rtk-filter",
    status: "in_progress",
    priority: "medium",
    durationMs: 240,
    tokensSaved: 6800,
  },
  {
    id: "t-3",
    title: "Verify BYOK Keychain storage isolation",
    branch: "chore/keychain-audit",
    status: "todo",
    priority: "high",
    durationMs: 180,
    tokensSaved: 1500,
  },
];

describe("VibeArbor Demo Board Metrics", () => {
  it("summarizes completion rate, average duration, and tokens saved", () => {
    const summary = summarizeBenchmark(SAMPLE_TASKS);
    expect(summary).toEqual({
      totalTasks: 3,
      completedTasks: 1,
      completionPercent: 33,
      averageDurationMs: 180,
      totalTokensSaved: 12500,
    });

    expect(summarizeBenchmark([])).toEqual({
      totalTasks: 0,
      completedTasks: 0,
      completionPercent: 0,
      averageDurationMs: 0,
      totalTokensSaved: 0,
    });
  });

  it("filters tasks by status and branch/title search query", () => {
    expect(filterTasks(SAMPLE_TASKS, "all", "")).toHaveLength(3);
    expect(filterTasks(SAMPLE_TASKS, "done", "").map((t) => t.id)).toEqual(["t-1"]);
    expect(filterTasks(SAMPLE_TASKS, "all", "rtk").map((t) => t.id)).toEqual(["t-2"]);
    expect(filterTasks(SAMPLE_TASKS, "todo", "keychain").map((t) => t.id)).toEqual(["t-3"]);
    expect(filterTasks(SAMPLE_TASKS, "done", "keychain")).toHaveLength(0);
  });

  it("cycles task status cleanly across todo -> in_progress -> done -> todo", () => {
    expect(nextTaskStatus("todo")).toBe("in_progress");
    expect(nextTaskStatus("in_progress")).toBe("done");
    expect(nextTaskStatus("done")).toBe("todo");
  });
});
