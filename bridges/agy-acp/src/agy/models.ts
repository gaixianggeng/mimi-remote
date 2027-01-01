import os from "node:os";
import type { Model } from "@mimi/appserver-kit/protocol/codex/v2/Model.ts";
import { errorText, logger } from "../util/logging.ts";
import type { AcpSessionOpenResult } from "../acp/types.ts";
import { SharedReadonlyAcp } from "./binary.ts";
import { isAgySuspension } from "./suspension.ts";
import { AGY_EFFORTS, configOption, effortChoices, reasoningEffort } from "./efforts.ts";

function buildModel(
  id: string,
  displayName: string,
  description: string,
  isDefault: boolean,
  efforts: string[],
  preferredDefaultEffort: string | undefined,
): Model {
  const defaultEffort =
    preferredDefaultEffort && efforts.includes(preferredDefaultEffort)
      ? preferredDefaultEffort
      : efforts.includes("medium")
        ? "medium"
        : efforts.includes("high")
          ? "high"
          : (efforts[0] ?? "none");
  return {
    id,
    model: id,
    upgrade: null,
    upgradeInfo: null,
    availabilityNux: null,
    displayName: displayName.trim() || id,
    description,
    modelSpecialty: null,
    hidden: false,
    supportedReasoningEfforts: efforts.map((reasoningEffort) => ({ reasoningEffort, description: "" })),
    defaultReasoningEffort: defaultEffort,
    inputModalities: ["text", "image"],
    supportsPersonality: false,
    multiAgentVersion: null,
    additionalSpeedTiers: [],
    serviceTiers: [{ id: "standard", name: "Standard", description: "Default Antigravity service tier" }],
    defaultServiceTier: null,
    availableAccessPrograms: null,
    isDefault,
  };
}

function effortsForBaseModel(
  baseId: string,
  availableIds: ReadonlySet<string>,
): string[] {
  const suffixed = AGY_EFFORTS.filter((effort) => availableIds.has(`${baseId}-${effort}`)
    || (effort === "xhigh" && availableIds.has(`${baseId}-extra`)));
  if (suffixed.length > 0) {
    return [...suffixed];
  }
  for (const effort of AGY_EFFORTS) {
    if (baseId.endsWith(`-${effort}`) && availableIds.has(baseId)) {
      return [effort];
    }
  }
  return [];
}

/**
 * 把 `agy acp` `session/new` 返回的 `configOptions`（`model` + `thought_level`）与
 * `models.availableModels` 组合为标准 `model/list` 条目。
 */
export function catalogAgyModels(openResult: AcpSessionOpenResult): Model[] {
  const configOptions = openResult.configOptions ?? [];
  const modelOpt = configOption(configOptions, "model");
  const thoughtOpt = configOption(configOptions, "thought_level");
  const availableModels = openResult.models?.availableModels ?? [];
  const availableIds = new Set(availableModels.map((entry) => entry.modelId));
  const fallbackEfforts = [...effortChoices(thoughtOpt).keys()];
  const preferredEffort = reasoningEffort(thoughtOpt?.currentValue);

  if (modelOpt?.options?.length) {
    const out: Model[] = [];
    let defaultMarked = false;
    for (const option of modelOpt.options) {
      const id = option.value.trim();
      if (!id) continue;
      const isDefault = !defaultMarked && id === modelOpt.currentValue;
      if (isDefault) defaultMarked = true;
      // 当前模型以该会话实际公布的选项为准。其他模型按其独立的变体列表展示。
      const efforts = isDefault && thoughtOpt?.options
        ? fallbackEfforts
        : effortsForBaseModel(id, availableIds);
      out.push(buildModel(id, option.name || id, option.description ?? "", isDefault, efforts, preferredEffort));
    }
    if (!defaultMarked && out[0]) {
      out[0].isDefault = true;
    }
    return out;
  }

  // 兜底：若某版 ACP 仅返回扁平 `models.availableModels`，原样导出。
  if (availableModels.length > 0) {
    const currentId = openResult.models?.currentModelId;
    let defaultMarked = false;
    const out = availableModels.map((entry) => {
      const isDefault = !defaultMarked && entry.modelId === currentId;
      if (isDefault) defaultMarked = true;
      return buildModel(entry.modelId, entry.name || entry.modelId, entry.description ?? "", isDefault, [], undefined);
    });
    if (!defaultMarked && out[0]) out[0].isDefault = true;
    return out;
  }

  return [];
}

export type DiscoverAgyModels = () => Promise<Model[]>;

export function acpModelDiscovery(sharedAcp: SharedReadonlyAcp): DiscoverAgyModels {
  return async () =>
    sharedAcp.use(async (client) => {
      const open = await client.sessionNew(os.tmpdir());
      await client.sessionClose(open.sessionId).catch(() => {});
      return catalogAgyModels(open);
    });
}

export interface ModelCatalogOptions {
  discover: DiscoverAgyModels;
  ttlMs?: number;
  failureCooldownMs?: number;
  log?: (message: string) => void;
}

export class ModelCatalog {
  private cached: Model[] | undefined;
  private fetchedAt = 0;
  private failedAt = 0;
  private inflight: Promise<Model[]> | undefined;

  constructor(private readonly options: ModelCatalogOptions) {}

  /** 收到新建会话的 `session/new` 结果时顺带刷新缓存，省去额外探测子进程；不得传入 `session/load` 结果。 */
  observeSessionOpen(openResult: AcpSessionOpenResult): void {
    const parsed = catalogAgyModels(openResult);
    if (parsed.length > 0) {
      this.inflight = undefined;
      this.cached = parsed;
      this.fetchedAt = Date.now();
      this.failedAt = 0;
    }
  }

  warm(): void {
    void this.list().catch((error) => {
      if (!isAgySuspension(error)) logger.debug("agy.models.warm_failed", { error: errorText(error) });
    });
  }

  async list(forceReload = false): Promise<Model[]> {
    const ttlMs = this.options.ttlMs ?? 300_000;
    const cooldownMs = this.options.failureCooldownMs ?? 15_000;
    const now = Date.now();
    if (!forceReload && this.cached && now - this.fetchedAt < ttlMs) {
      return this.cached;
    }
    if (this.inflight) return this.inflight;
    if (!forceReload && this.failedAt > 0 && now - this.failedAt < cooldownMs) {
      return this.cached ?? [];
    }
    const run: Promise<Model[]> = Promise.resolve()
      .then(() => this.options.discover())
      .then((models) => {
        if (this.inflight !== run) return this.cached ?? models;
        if (models.length > 0) {
          this.cached = models;
          this.fetchedAt = Date.now();
          this.failedAt = 0;
        } else {
          this.failedAt = Date.now();
        }
        return models.length > 0 ? models : (this.cached ?? []);
      })
      .catch((error) => {
        if (this.inflight !== run) return this.cached ?? [];
        this.failedAt = Date.now();
        if (!isAgySuspension(error)) this.options.log?.(`agy model discovery failed: ${errorText(error)}`);
        if (this.cached) return this.cached;
        throw error;
      })
      .finally(() => {
        if (this.inflight === run) this.inflight = undefined;
      });
    this.inflight = run;
    return run;
  }
}
