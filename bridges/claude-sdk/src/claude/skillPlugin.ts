// 受限档位不加载设置来源（#488），用户与项目技能、项目自定义命令改由适配器合成的本地插件加载
// （#775）。插件只含 skills/ 与 commands/，不带 hooks、MCP、agents 与设置；技能 frontmatter 里的
// hook 由 sandboxPolicy 的 disableAllHooks 关闭。实测（Claude Code 2.1.294 / 2.1.301）：这样加载后
// 技能照常展开，越界写入、出网与软链接逃逸仍被拒绝。
import { realpathSync } from "node:fs";
import { cp, mkdir, mkdtemp, readdir, realpath, rm, stat, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { frontmatterName, projectDirs, typeable } from "./skillCommand.ts";

/** 插件名即命令前缀：`/mimi:名称` 总能展开；裸 `/名称` 只在 SKILL.md 写了 name 时才展开（实测）。 */
export const SKILL_PLUGIN_NAME = "mimi";

export interface SkillPlugin {
  path: string;
  /** 可以写成 `/名称` 的技能与命令名，发送前改写成 `/mimi:名称`。 */
  names: ReadonlySet<string>;
  /** 加载时的唯一技能来源。names 同时包含命令与别名，不能据此核对附件。 */
  hasSkill(skill: { name: string; path: string }): boolean;
  dispose(): Promise<void>;
}

async function isKind(target: string, kind: "file" | "directory"): Promise<boolean> {
  return stat(target).then(
    (entry) => (kind === "file" ? entry.isFile() : entry.isDirectory()),
    () => false,
  );
}

/**
 * 在 parent 下生成插件目录；用户与项目都没有技能和命令时不生成。用户级优先、项目目录近的优先，
 * 与 CLI 一致（实测）。技能只收带 SKILL.md 的目录（含指向目录的软链接），条目软链接回原位置；CLI
 * 不加载 commands/ 里逐个文件的软链接（实测），命令文件按同样的优先顺序复制进来。
 */
export async function createSkillPlugin(cwd: string, userDir: string, parent = os.tmpdir()): Promise<SkillPlugin | undefined> {
  // 查找范围与提前技能的判断（skillCommand）共用，两边认的是同一批技能。
  const projects = projectDirs(cwd);
  const skills = new Map<string, string>();
  // 命令或不同来源的同名声明无法唯一对应技能。同一文件的目录别名仍算一处。
  const sources = new Map<string, string | undefined>();
  function record(name: string, source?: string) {
    if (sources.has(name) && sources.get(name) !== source) sources.set(name, undefined);
    else sources.set(name, source);
  }
  for (const base of [path.join(userDir, "skills"), ...projects.map((dir) => path.join(dir, ".claude", "skills"))]) {
    for (const folder of await readdir(base).catch(() => [] as string[])) {
      const file = path.join(base, folder, "SKILL.md");
      if (skills.has(folder) || !typeable(folder) || !(await isKind(file, "file"))) continue;
      skills.set(folder, path.join(base, folder));
      const source = await realpath(file).catch(() => undefined);
      record(folder, source);
      const declared = frontmatterName(file);
      if (declared && typeable(declared)) record(declared, source);
    }
  }
  const commandDirs: string[] = [];
  for (const commands of [path.join(userDir, "commands"), ...projects.map((dir) => path.join(dir, ".claude", "commands"))]) {
    if (!(await isKind(commands, "directory"))) continue;
    commandDirs.push(commands);
    for (const file of await readdir(commands)) {
      if (file.endsWith(".md") && typeable(file.slice(0, -3))) record(file.slice(0, -3));
    }
  }
  if (!skills.size && !commandDirs.length) return undefined;

  const root = await mkdtemp(path.join(parent, "mimi-claude-skills-"));
  const dispose = () => rm(root, { recursive: true, force: true });
  // Windows 创建目录软链接需要开发者模式；junction 不需要，且目标都是绝对路径。
  const linkType = process.platform === "win32" ? "junction" : "dir";
  try {
    await mkdir(path.join(root, ".claude-plugin"));
    await writeFile(
      path.join(root, ".claude-plugin", "plugin.json"),
      JSON.stringify({ name: SKILL_PLUGIN_NAME, description: "Mimi Remote 受限档位的用户与项目技能", version: "1.0.0" }),
    );
    await mkdir(path.join(root, "skills"));
    for (const [folder, target] of skills) await symlink(target, path.join(root, "skills", folder), linkType);
    for (const commands of commandDirs) {
      // 先复制的优先：已有的同名文件不覆盖。只复制 .md 与子目录，软链接取其内容。
      await cp(commands, path.join(root, "commands"), {
        recursive: true,
        force: false,
        errorOnExist: false,
        dereference: true,
        filter: (source) => stat(source).then((entry) => entry.isDirectory() || source.endsWith(".md"), () => false),
      });
    }
  } catch (error) {
    await dispose();
    throw error;
  }
  const names = new Set(sources.keys());
  const hasSkill: SkillPlugin["hasSkill"] = ({ name, path: file }) => {
    const source = sources.get(name);
    if (!source) return false;
    try {
      return source === realpathSync(file) && source === realpathSync(path.join(root, "skills", name, "SKILL.md"));
    } catch {
      return false;
    }
  };
  return { path: root, names, hasSkill, dispose };
}
