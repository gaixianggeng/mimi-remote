import type { AcpConfigOption } from "../acp/types.ts";

export const AGY_EFFORTS = ["none", "low", "medium", "high", "xhigh", "max"] as const;

export function reasoningEffort(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const value = raw.trim().toLowerCase();
  if (value === "extra") return "xhigh";
  return AGY_EFFORTS.find((effort) => effort === value);
}

export function configOption(options: readonly AcpConfigOption[], id: string): AcpConfigOption | undefined {
  return options.find((option) => option.id === id) ?? options.find((option) => option.category === id);
}

export function effortChoices(option: AcpConfigOption | undefined): Map<string, string> {
  const choices = new Map<string, string>();
  for (const entry of option?.options ?? []) {
    const effort = reasoningEffort(entry.value);
    if (effort) choices.set(effort, entry.value);
  }
  return choices;
}
