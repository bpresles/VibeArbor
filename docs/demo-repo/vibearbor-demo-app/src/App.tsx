import { useMemo, useState, type FormEvent } from "react";
import {
  filterTasks,
  nextTaskStatus,
  summarizeBenchmark,
  type BoardTask,
  type TaskPriority,
  type TaskStatus,
} from "./metrics";

const INITIAL_TASKS: BoardTask[] = [
  {
    id: "va-101",
    title: "Compile oxc parser & Tailwind v4 CSS pipeline",
    branch: "feat/oxc-tailwind",
    status: "done",
    priority: "high",
    durationMs: 95,
    tokensSaved: 5400,
  },
  {
    id: "va-102",
    title: "Run parallel worktree dev servers with auto-port",
    branch: "feat/multi-port",
    status: "in_progress",
    priority: "high",
    durationMs: 140,
    tokensSaved: 3900,
  },
  {
    id: "va-103",
    title: "Audit secret-free persistence & Keychain isolation",
    branch: "chore/secret-audit",
    status: "done",
    priority: "medium",
    durationMs: 110,
    tokensSaved: 2800,
  },
  {
    id: "va-104",
    title: "Add unit tests for benchmark board filters",
    branch: "test/board-filters",
    status: "todo",
    priority: "low",
    durationMs: 75,
    tokensSaved: 1900,
  },
];

const STATUS_LABELS: Record<TaskStatus, string> = {
  todo: "To Do",
  in_progress: "In Progress",
  done: "Done",
};

export function App() {
  const [tasks, setTasks] = useState<BoardTask[]>(INITIAL_TASKS);
  const [statusFilter, setStatusFilter] = useState<TaskStatus | "all">("all");
  const [query, setQuery] = useState("");
  const [newTitle, setNewTitle] = useState("");
  const [newBranch, setNewBranch] = useState("feat/new-task");
  const [newPriority, setNewPriority] = useState<TaskPriority>("medium");

  const summary = useMemo(() => summarizeBenchmark(tasks), [tasks]);
  const visibleTasks = useMemo(
    () => filterTasks(tasks, statusFilter, query),
    [tasks, statusFilter, query]
  );

  function handleCycleStatus(id: string) {
    setTasks((prev) =>
      prev.map((task) =>
        task.id === id ? { ...task, status: nextTaskStatus(task.status) } : task
      )
    );
  }

  function handleAddTask(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const title = newTitle.trim();
    if (!title) return;

    const branch = newBranch.trim() || "feat/workspace-task";
    const created: BoardTask = {
      id: `va-${Date.now().toString(36)}`,
      title,
      branch,
      status: "todo",
      priority: newPriority,
      durationMs: 100,
      tokensSaved: 2200,
    };
    setTasks((prev) => [created, ...prev]);
    setNewTitle("");
  }

  return (
    <div className="board-shell">
      <header className="board-header">
        <div>
          <h1>VibeArbor Task &amp; Benchmark Board</h1>
          <p>Local-first iPadOS workspace demo &middot; Vite HMR + Bun Test + TypeScript</p>
        </div>
        <span className="pill-badge">Local Dev Preview</span>
      </header>

      <section className="metrics-grid" aria-label="Benchmark Summary">
        <div className="metric-card">
          <div className="metric-label">Completion</div>
          <div className="metric-value">{summary.completionPercent}%</div>
        </div>
        <div className="metric-card">
          <div className="metric-label">Tasks Done</div>
          <div className="metric-value">
            {summary.completedTasks} / {summary.totalTasks}
          </div>
        </div>
        <div className="metric-card">
          <div className="metric-label">Avg Latency</div>
          <div className="metric-value">{summary.averageDurationMs} ms</div>
        </div>
        <div className="metric-card">
          <div className="metric-label">RTK Tokens Saved</div>
          <div className="metric-value">{summary.totalTokensSaved.toLocaleString()}</div>
        </div>
      </section>

      <form className="add-form" onSubmit={handleAddTask}>
        <input
          className="task-input"
          type="text"
          placeholder="Add a workspace task..."
          value={newTitle}
          onChange={(e) => setNewTitle(e.target.value)}
          aria-label="New task title"
        />
        <input
          className="select-input"
          type="text"
          placeholder="Branch name"
          value={newBranch}
          onChange={(e) => setNewBranch(e.target.value)}
          aria-label="Task branch"
        />
        <select
          className="select-input"
          value={newPriority}
          onChange={(e) => setNewPriority(e.target.value as TaskPriority)}
          aria-label="Task priority"
        >
          <option value="high">High</option>
          <option value="medium">Medium</option>
          <option value="low">Low</option>
        </select>
        <button className="primary-btn" type="submit">
          Add Task
        </button>
      </form>

      <div className="controls-bar">
        <input
          className="search-input"
          type="search"
          placeholder="Filter by title or worktree branch..."
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          aria-label="Filter tasks"
        />
        <div className="filter-tabs" role="tablist" aria-label="Status Filter">
          {(["all", "todo", "in_progress", "done"] as const).map((status) => (
            <button
              key={status}
              type="button"
              className={`filter-btn ${statusFilter === status ? "active" : ""}`}
              onClick={() => setStatusFilter(status)}
            >
              {status === "all" ? "All" : STATUS_LABELS[status]}
            </button>
          ))}
        </div>
      </div>

      <section className="task-list" aria-label="Workspace Tasks">
        {visibleTasks.length === 0 ? (
          <div className="empty-state">No tasks match the current filter.</div>
        ) : (
          visibleTasks.map((task) => (
            <article className="task-card" key={task.id}>
              <div className="task-main">
                <div className="task-title">{task.title}</div>
                <div className="task-meta">
                  <span className="task-branch">{task.branch}</span>
                  <span>Priority: {task.priority}</span>
                  <span>{task.durationMs} ms</span>
                  <span>{task.tokensSaved.toLocaleString()} tokens saved</span>
                </div>
              </div>
              <button
                type="button"
                className="status-btn"
                data-status={task.status}
                onClick={() => handleCycleStatus(task.id)}
                title="Click to cycle status"
              >
                {STATUS_LABELS[task.status]}
              </button>
            </article>
          ))
        )}
      </section>
    </div>
  );
}

export default App;
