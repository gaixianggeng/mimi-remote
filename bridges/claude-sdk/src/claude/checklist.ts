type Data = Record<string, unknown>;
export const object = (value: unknown): Data | undefined =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? value as Data : undefined;
export const identifier = (value: unknown): string | undefined =>
  typeof value === "string" && value.trim() === value && value.length > 0 && value.length <= 512 ? value : undefined;
export const preview = (value: unknown): string | undefined => {
  if (typeof value !== "string") return;
  const text = value.trim();
  return text.length > 160 ? text.slice(0, 159) + "…" : text || undefined;
};

type Step = { taskId?: string; step: string; status: string; dependencies?: string[]; owner?: string };
export type Plan = { plan: Step[]; isCompleteList: boolean; source: "todos" | "tasks" };
export const checklistNames = new Set(["TaskCreate", "TaskGet", "TaskUpdate", "TaskList", "TodoWrite"]);

function status(raw: unknown): string | undefined {
  if (raw === "in_progress") return "inProgress";
  if (raw === "pending" || raw === "completed") return raw;
  return undefined;
}

function identifiers(raw: unknown): string[] {
  return Array.isArray(raw) ? [...new Set(raw.flatMap(value => identifier(value) ?? []))] : [];
}

function parseTask(raw: unknown): Step | undefined {
  const row = object(raw);
  const taskId = identifier(row?.id);
  const step = preview(row?.subject);
  if (!row || !taskId || !step) return;
  return { taskId, step, status: status(row.status) ?? "unknown", dependencies: identifiers(row.blockedBy), owner: preview(row.owner) };
}

// Keep both lists independent. A single TaskCreate/TaskGet cannot establish
// that no other tasks exist in this Claude workspace.
export class ClaudeChecklist {
  private tasks = new Map<string, Step>();
  private complete = false;

  restore(plan: Plan | undefined): void {
    this.tasks.clear();
    this.complete = false;
    if (plan?.source !== "tasks") return;
    for (const row of plan.plan) if (row.taskId) this.tasks.set(row.taskId, row);
    this.complete = plan.isCompleteList;
  }

  apply(name: string, input: Data, result: Data): Plan | undefined {
    if (result.success === false || result.error || result.detachedToolCall) return;
    switch (name) {
      case "TodoWrite": {
        if (!Array.isArray(result.newTodos)) return;
        const plan: Step[] = [];
        for (const todo of result.newTodos) {
          const step = preview(object(todo)?.content);
          if (!step) return;
          plan.push({ step, status: status(object(todo)?.status) ?? "unknown" });
        }
        return { plan, isCompleteList: true, source: "todos" };
      }
      case "TaskList": {
        if (!Array.isArray(result.tasks)) return;
        const tasks = new Map<string, Step>();
        for (const entry of result.tasks) {
          const row = parseTask(entry);
          if (!row?.taskId || tasks.has(row.taskId)) return;
          tasks.set(row.taskId, row);
        }
        this.tasks = tasks;
        this.complete = true;
        break;
      }
      case "TaskGet":
      case "TaskCreate": {
        const row = parseTask(result.task);
        if (!row?.taskId || (name === "TaskGet" && row.taskId !== input.taskId)) return;
        if (name === "TaskCreate") {
          if (this.tasks.has(row.taskId)) return;
          row.status = "pending";
        } else {
          row.owner ??= this.tasks.get(row.taskId)?.owner;
        }
        this.tasks.set(row.taskId, row);
        if (name === "TaskGet") this.link(row.taskId, object(result.task)?.blocks);
        break;
      }
      case "TaskUpdate": {
        const id = identifier(input.taskId);
        if (!id || result.taskId !== id || result.success !== true || !Array.isArray(result.updatedFields)) return;
        const changed = new Set(result.updatedFields);
        const appliedStatus = object(result.statusChange)?.to ?? input.status;
        // Claude Code reports "deleted" as a field of its own. Older replies used "status".
        if (changed.has("deleted") || (changed.has("status") && input.status === "deleted")) {
          if (input.status !== "deleted" || appliedStatus !== "deleted") return;
          let removed = this.tasks.delete(id);
          // A partial list can include dependants without the deleted task itself.
          for (const [key, row] of this.tasks) {
            if (!row.dependencies?.includes(id)) continue;
            this.tasks.set(key, { ...row, dependencies: row.dependencies.filter(d => d !== id) });
            removed = true;
          }
          if (!removed) return;
          break;
        }
        const previous = this.tasks.get(id);
        if (!previous) {
          this.complete = false;
          return;
        }
        const row = { ...previous };
        if (changed.has("subject")) row.step = preview(input.subject) ?? row.step;
        if (changed.has("owner")) row.owner = preview(input.owner);
        if (changed.has("status")) row.status = status(appliedStatus) ?? "unknown";
        if (changed.has("blockedBy") || changed.has("addBlockedBy")) {
          row.dependencies = [...new Set([...(row.dependencies ?? []), ...identifiers(input.addBlockedBy)])].filter(d => d !== id);
        }
        if (changed.has("blocks") || changed.has("addBlocks")) this.link(id, input.addBlocks);
        this.tasks.set(id, row);
        break;
      }
      default: return;
    }
    return { plan: [...this.tasks.values()], isCompleteList: this.complete, source: "tasks" };
  }

  private link(id: string, targets: unknown): void {
    for (const key of identifiers(targets)) {
      const row = this.tasks.get(key);
      if (row && key !== id && !row.dependencies?.includes(id)) {
        this.tasks.set(key, { ...row, dependencies: [...(row.dependencies ?? []), id] });
      }
    }
  }
}
