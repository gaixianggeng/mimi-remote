import { RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import type { AcpClient } from "../acp/client.ts";
import type { AcpConfigOption, AcpSessionOpenResult } from "../acp/types.ts";
import { configOption, effortChoices, reasoningEffort } from "../agy/efforts.ts";
import type { AgyRunSettings } from "./settings.ts";

type Selection = Pick<AgyRunSettings, "model" | "effort">;

/** 每个 ACP 会话独立维护实际配置，不能用它改写账户的默认模型。 */
export class SessionModels {
  private options: AcpConfigOption[] | undefined;
  private revision = 0;
  model?: string;
  effort?: string;

  constructor(open?: AcpSessionOpenResult) {
    if (open?.configOptions) this.observe(open.configOptions);
    this.model ??= open?.models?.currentModelId;
  }

  get snapshot() {
    if (!this.model) return undefined;
    const option = configOption(this.options ?? [], "thought_level");
    return {
      model: this.model,
      reasoningEffort: this.effort ?? null,
      // 省略代表旧 ACP 没有返回配置，空数组才代表不支持思考档位。
      supportedReasoningEfforts: this.options ? [...effortChoices(option).keys()] : undefined,
    };
  }

  observe(options: AcpConfigOption[]): void {
    this.revision++;
    this.options = options;
    this.model = configOption(options, "model")?.currentValue ?? this.model;
    // 配置列表是完整快照。切换到不提供思考档位的模型时不能继承旧值。
    this.effort = reasoningEffort(configOption(options, "thought_level")?.currentValue);
  }

  async apply(client: AcpClient, sessionId: string, requested: Selection): Promise<void> {
    const { model, effort } = requested;
    if (model && model !== this.model) {
      const option = configOption(this.options ?? [], "model");
      if (option?.options?.length && !option.options.some((entry) => entry.value === model)) {
        throw RpcError.invalidParams("Antigravity 当前没有这个模型，请刷新模型列表后重新选择。");
      }
      const revision = this.revision;
      const response = await client.sessionSetConfigOption(sessionId, option?.id ?? "model", model);
      if (response.configOptions) this.observe(response.configOptions);
      else if (revision === this.revision) {
        // 旧版成功响应可能为空，未知新模型的默认档位，下一步须重新设置。
        this.model = model;
        this.options = undefined;
        this.effort = undefined;
      }
      if (this.model !== model) {
        throw RpcError.invalidParams("Antigravity 未切换到所选模型，请刷新模型列表后重试。");
      }
    }

    if (!effort || this.effort === effort) return;
    const option = configOption(this.options ?? [], "thought_level");
    const value = effortChoices(option).get(effort);
    if (!value && (option?.options || (this.options?.length && !option))) {
      throw RpcError.invalidParams("当前 Antigravity 模型不支持所选思考档位，请重新选择。");
    }
    const revision = this.revision;
    const response = await client.sessionSetConfigOption(sessionId, option?.id ?? "thought_level", value ?? effort);
    if (response.configOptions) this.observe(response.configOptions);
    else if (revision === this.revision) this.effort = effort;
    if (this.effort !== effort || (model && this.model !== model)) {
      throw RpcError.invalidParams("Antigravity 未应用所选模型或思考档位，请刷新后重试。");
    }
  }
}
