// 技能附件能否写成 `/名称` 交给 CLI 当命令执行。CLI 只认名字，不认附件里的 path：名字落到别的技能、
// 内置命令（compact、clear 等）或 CLI 自带技能上时，执行的就不是用户选的那个。
// 实测（Claude Code 2.1.294 / 2.1.301）：用户与项目技能会遮蔽同名的内置命令和自带技能；同名技能
// 用户级优先、离 cwd 近的项目目录优先；目录名与 frontmatter 里的 name 都能调用。
import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import path from "node:path";

type SkillInput = { name: string; path: string };

/** 能作为 `/名称` 输入的名字：不含空白、`/`、插件前缀用的 `:`。 */
export function typeable(name: string): boolean {
  return /^[^\s/:]+$/.test(name) && !name.startsWith(".");
}

function real(target: string): string | undefined {
  try {
    return realpathSync(target);
  } catch {
    return undefined;
  }
}

export function isWithin(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return relative !== ".." && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

function matchesSkillPath(skill: SkillInput): boolean {
  return typeable(skill.name) && path.basename(skill.path) === "SKILL.md" && path.basename(path.dirname(skill.path)) === skill.name;
}

/**
 * 执行身份不明确时，区分当前工作区或用户的 Claude 技能与外部技能。
 * 与 skills/list 一样只认两个授权根下的真实文件，不扫描父目录，不读取附件正文。
 */
export function isCatalogSkillSource(skill: SkillInput, cwd: string, configDir: string): boolean {
  if (!matchesSkillPath(skill) || !path.isAbsolute(skill.path)) return false;
  for (const [base, directory] of [[cwd, ".claude/skills"], [configDir, "skills"]] as const) {
    const owner = real(base);
    const root = owner && real(path.join(owner, directory));
    if (!owner || !root || !isWithin(owner, root)) continue;
    if (path.join(root, skill.name, "SKILL.md") !== skill.path) continue;
    const file = real(skill.path);
    if (!file || !isWithin(root, file)) return false;
    try {
      return lstatSync(file).isFile();
    } catch {
      return false;
    }
  }
  return false;
}

/** 与 CLI 相同的项目目录：从 cwd 逐级向上直到 git 根（含 worktree 的 `.git` 文件），不在仓库里时到文件系统根。 */
export function projectDirs(cwd: string): string[] {
  const dirs: string[] = [];
  for (let dir = path.resolve(cwd); ; dir = path.dirname(dir)) {
    dirs.push(dir);
    if (path.dirname(dir) === dir || existsSync(path.join(dir, ".git"))) return dirs;
  }
}

export function claudeCommandRoots(configDir: string | undefined, projects: readonly string[]) {
  const roots = projects.map((base) => ({ base, directory: path.join(base, ".claude", "commands") }));
  if (configDir !== undefined) roots.unshift({ base: configDir, directory: path.join(configDir, "commands") });
  return roots;
}

export function claudeCommandPath(directory: string, name: string): string {
  return path.join(directory, `${name}.md`);
}

function entries(dir: string): string[] {
  try {
    return readdirSync(dir);
  } catch {
    return [];
  }
}

export function frontmatterName(file: string): string | undefined {
  let text: string;
  try {
    text = readFileSync(file, "utf8");
  } catch {
    return undefined;
  }
  const front = /^---\r?\n([\s\S]*?)\r?\n---/.exec(text)?.[1];
  const raw = front && /^name:[ \t]*(.*)$/m.exec(front)?.[1]?.trim();
  return raw ? raw.replace(/^(["'])(.*)\1$/, "$2") : undefined;
}

/**
 * 只有附件的 path 就是 CLI 加载的用户或项目技能、且这个名字在这些目录里只有它一处定义时才返回 true。
 * 不复现 CLI 的优先级：同名定义（其他技能目录、其他技能 frontmatter 里的 name、自定义命令）只要不止一处
 * 就不当命令。path 不在 CLI 加载的目录里（例如 Codex 的技能，#370）同样不当命令。插件与托管策略里的
 * 技能不核对。完全访问档由 CLI 直接加载这些目录；受限档位经合成插件加载同一批技能（见 skillPlugin，
 * 查找范围与本文件共用），同样适用。
 */
export function runsAsClaudeCommand(skill: SkillInput, cwd: string, configDir: string): boolean {
  const { name } = skill;
  if (!matchesSkillPath(skill)) return false;
  const selected = real(path.dirname(skill.path));
  if (!selected) return false;
  const projects = projectDirs(cwd);
  let loaded = false;
  for (const root of [path.join(configDir, "skills"), ...projects.map((dir) => path.join(dir, ".claude", "skills"))]) {
    for (const folder of entries(root)) {
      const file = path.join(root, folder, "SKILL.md");
      if (!existsSync(file)) continue;
      // 同一个技能可能经软链接出现在几处，按真实路径算作一处。
      if (real(path.join(root, folder)) === selected) {
        loaded ||= folder === name;
        continue;
      }
      if (folder === name || frontmatterName(file) === name) return false;
    }
  }
  if (!loaded) return false;
  return !claudeCommandRoots(configDir, projects).some(({ directory }) =>
    existsSync(claudeCommandPath(directory, name)),
  );
}
