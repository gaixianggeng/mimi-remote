import type { AcpElicitationResult } from "../acp/types.ts";

type Fields = Record<string, unknown>;
type Validator = (value: unknown) => boolean;

function object(raw: unknown): raw is Fields {
  return !!raw && typeof raw === "object" && !Array.isArray(raw);
}

const sensitive = /pass(?:word|phrase|code)|(?:api|private|secret)[_ -]?key|access[_ -]?token|refresh[_ -]?token|credentials?|recovery[_ -]?code|credit[_ -]?card|one[_ -]?time[_ -]?code|密码|口令|私钥|密钥|令牌|验证码|银行卡|(?:^|\W)(?:otp|pin|token|secret|cvv|cvc)(?:\W|$)|payment[_ -]?card/i;

function choices(field: Fields): string[] | undefined {
  if (Array.isArray(field.enum)) return field.enum;
  const variants = field.oneOf ?? field.anyOf;
  if (Array.isArray(variants)) return variants.map((entry) => entry?.const);
  return undefined;
}

function bounded(value: number, min: unknown, max: unknown): boolean {
  return (min === undefined || (typeof min === "number" && value >= min)) &&
    (max === undefined || (typeof max === "number" && value <= max));
}

function validRange(min: unknown, max: unknown, integer = false): boolean {
  const limit = (n: unknown) => n === undefined ||
    (typeof n === "number" && Number.isFinite(n) && (!integer || (Number.isSafeInteger(n) && n >= 0)));
  return limit(min) && limit(max) && (typeof min !== "number" || typeof max !== "number" || min <= max);
}

function validator(field: Fields): Validator | undefined {
  if (field.writeOnly || field.isSecret || field.secret || field.sensitive || field.pattern || field.format ||
      field.$ref || field.allOf || field.not || field.properties || field.const !== undefined ||
      field.exclusiveMinimum !== undefined || field.exclusiveMaximum !== undefined || field.multipleOf !== undefined) return undefined;
  const hasChoices = field.enum !== undefined || field.oneOf !== undefined || field.anyOf !== undefined;
  if (hasChoices && field.type !== "string" && field.type !== undefined) return undefined;
  if (field.title !== undefined && typeof field.title !== "string") return undefined;
  if (field.description !== undefined && typeof field.description !== "string") return undefined;
  switch (field.type) {
    case "boolean": return (v) => typeof v === "boolean";
    case "integer":
    case "number":
      if (!validRange(field.minimum, field.maximum)) return undefined;
      return (v) => typeof v === "number" && Number.isFinite(v) &&
        (field.type !== "integer" || Number.isSafeInteger(v)) && bounded(v, field.minimum, field.maximum);
    case "array": {
      if (!object(field.items) || (field.items.type && field.items.type !== "string") ||
          !choices(field.items) || field.items.oneOf || !validRange(field.minItems, field.maxItems, true)) return undefined;
      const valid = validator({ ...field.items, type: "string" });
      if (!valid) return undefined;
      return (v) => Array.isArray(v) && bounded(v.length, field.minItems, field.maxItems) &&
        new Set(v).size === v.length && v.every(valid);
    }
    case undefined:
    case "string": {
      const values = choices(field);
      if ((!field.type || hasChoices) && !values) return undefined;
      if (!validRange(field.minLength, field.maxLength, true)) return undefined;
      if (values && (!values.length || values.length > 128 || !values.every((v) => typeof v === "string" && v.trim().length > 0)
          || new Set(values).size !== values.length)) return undefined;
      if (field.enumNames !== undefined && (!Array.isArray(field.enumNames) || field.enumNames.length !== values?.length ||
          !field.enumNames.every((name) => typeof name === "string"))) return undefined;
      if ([field.enum, field.oneOf, field.anyOf].filter((x) => x !== undefined).length > 1) return undefined;
      return (v) => typeof v === "string" && (!values || values.includes(v)) &&
        bounded(Array.from(v).length, field.minLength, field.maxLength);
    }
    default: return undefined;
  }
}

function projectedChoices(field: Fields): Fields {
  const variants = field.oneOf ?? field.anyOf;
  if (Array.isArray(variants)) {
    return { enum: choices(field), enumNames: variants.map((entry) => typeof entry.title === "string" ? entry.title : entry.const) };
  }
  return { enum: field.enum, enumNames: field.enumNames };
}

// 只接收有会话归属的普通表单。URL、登录、机密及手机无法表达的嵌套字段不转发。
export function elicitationForm(request: Fields, threadId: string, turnId: string) {
  const schema = request.requestedSchema;
  if (request.mode !== "form" || request.sessionId !== threadId || request.requestId !== undefined ||
      request.url !== undefined || typeof request.message !== "string" || !request.message.trim() ||
      request.message.length > 4096 || sensitive.test(request.message) ||
      !object(schema) || schema.type !== "object" || !object(schema.properties) || schema.$ref ||
      schema.oneOf || schema.allOf || schema.anyOf || JSON.stringify(schema).length > 65_536) return undefined;
  const entries = Object.entries(schema.properties);
  if (!entries.length || entries.length > 64) return undefined;
  const required = schema.required ?? [];
  const checks = new Map<string, Validator>();
  const properties: Fields = Object.create(null);
  for (const [key, field] of entries) {
    if (!key.trim() || ["__proto__", "prototype", "constructor"].includes(key) || !object(field)) return undefined;
    const valid = validator(field);
    if (!valid || sensitive.test([key, field.title, field.description].join(" "))) return undefined;
    checks.set(key, valid);
    const description = ["Antigravity", request.message.trim(), field.description]
      .filter((v, i, all) => typeof v === "string" && v && all.indexOf(v) === i).join("\n");
    // 不复制 _meta、默认答案或任意扩展到移动端。
    const projected: Fields = { type: field.type ?? "string", title: field.title, description, ...projectedChoices(field) };
    for (const name of ["minLength", "maxLength", "minimum", "maximum", "minItems", "maxItems"]) {
      if (field[name] !== undefined) projected[name] = field[name];
    }
    if (field.type === "array" && object(field.items)) {
      projected.items = { type: "string", ...projectedChoices(field.items) };
    }
    properties[key] = projected;
  }
  if (!Array.isArray(required) || !required.every((key) => typeof key === "string" && checks.has(key))) return undefined;
  return {
    method: "mcpServer/elicitation/request",
    params: {
      threadId, turnId, mode: "form", serverName: "Antigravity", mimiAgyForm: true, message: request.message,
      requestedSchema: { type: "object", properties, required },
      startedAtMs: Date.now(),
    },
    answer(response: unknown): AcpElicitationResult {
      if (object(response) && response.action === "decline") return { action: "decline" };
      if (!object(response) || response.action !== "accept" || !object(response.content)) return { action: "cancel" };
      const content = response.content;
      if (required.some((key) => !Object.hasOwn(content, key))) return { action: "cancel" };
      for (const [key, value] of Object.entries(content)) {
        if (!checks.get(key)?.(value)) return { action: "cancel" };
      }
      return { action: "accept", content };
    },
  };
}
