export type TaskStatus = "todo" | "in_progress" | "done";
export type TaskPriority = "low" | "medium" | "high";

export interface BoardTask {
  id: string;
  title: string;
  branch: string;
  status: TaskStatus;
  priority: TaskPriority;
  durationMs: number;
  tokensSaved: number;
}

export interface BenchmarkSummary {
  totalTasks: number;
  completedTasks: number;
  completionPercent: number;
  averageDurationMs: number;
  totalTokensSaved: number;
}

/**
 * Computes aggregated completion and benchmark metrics for the task board.
 */
export function summarizeBenchmark(tasks: readonly BoardTask[]): BenchmarkSummary {
  if (tasks.length === 0) {
    return {
      totalTasks: 0,
      completedTasks: 0,
      completionPercent: 0,
      averageDurationMs: 0,
      totalTokensSaved: 0,
    };
  }

  let completedTasks = 0;
  let totalDurationMs = 0;
  let totalTokensSaved = 0;

  for (const task of tasks) {
    if (task.status === "done") {
      completedTasks += 1;
    }
    totalDurationMs += Math.max(0, task.durationMs);
    totalTokensSaved += Math.max(0, task.tokensSaved);
  }

  const completionPercent = Math.round((completedTasks / tasks.length) * 100);
  const averageDurationMs = Math.round(totalDurationMs / tasks.length);

  return {
    totalTasks: tasks.length,
    completedTasks,
    completionPercent,
    averageDurationMs,
    totalTokensSaved,
  };
}

/**
 * Filters tasks by status and optional case-insensitive search query on title or branch.
 */
export function filterTasks(
  tasks: readonly BoardTask[],
  statusFilter: TaskStatus | "all",
  query: string
): BoardTask[] {
  const normalizedQuery = query.trim().toLowerCase();
  return tasks.filter((task) => {
    if (statusFilter !== "all" && task.status !== statusFilter) {
      return false;
    }
    if (!normalizedQuery) {
      return true;
    }
    return (
      task.title.toLowerCase().includes(normalizedQuery) ||
      task.branch.toLowerCase().includes(normalizedQuery)
    );
  });
}

/**
 * Cycles a task's workflow status: todo -> in_progress -> done -> todo.
 */
export function nextTaskStatus(current: TaskStatus): TaskStatus {
  switch (current) {
    case "todo":
      return "in_progress";
    case "in_progress":
      return "done";
    case "done":
      return "todo";
  }
}
