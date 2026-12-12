import { constants } from "node:fs";
import { lstat, open, opendir, realpath, stat } from "node:fs/promises";
import path from "node:path";
import { claudeCommandPath, claudeCommandRoots, typeable } from "../claude/skillCommand.ts";
import { claudeConfigDir } from "../claude/transcripts.ts";
import { RpcError } from "../rpc/frames.ts";

const MAX_SKILLS_PER_ROOT = 256;
const MAX_DIRECTORY_ENTRIES = 1024;
const MAX_METADATA_BYTES = 16 * 1024;

interface SkillEntry {
  name: string;
  description: string;
  path: string;
  scope: "repo" | "user";
  enabled: boolean;
}

interface SkillCandidate {
  entry: SkillEntry;
  canonicalPath: string;
  declaredName?: string;
}

function isWithin(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return relative !== ".." && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

async function canonicalDirectory(directory: string): Promise<string | undefined> {
  try {
    const canonical = await realpath(directory);
    return (await stat(canonical)).isDirectory() ? canonical : undefined;
  } catch {
    return undefined;
  }
}

function frontmatterField(frontmatter: string, field: "name" | "description"): string | undefined {
  const prefix = `${field}:`;
  const line = frontmatter.split(/\r?\n/).find((value) => value.startsWith(prefix));
  return line?.slice(prefix.length).trim().replace(/^(["'])(.*)\1$/, "$2") || undefined;
}

async function readSkillMetadata(filePath: string, root: string) {
  try {
    const canonicalPath = await realpath(filePath);
    if (!isWithin(root, canonicalPath) || !(await lstat(canonicalPath)).isFile()) return undefined;
    const file = await open(canonicalPath, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
    try {
      const opened = await file.stat();
      const current = await lstat(canonicalPath);
      if (!opened.isFile() || opened.dev !== current.dev || opened.ino !== current.ino ||
          await realpath(canonicalPath) !== canonicalPath) return undefined;
      const buffer = Buffer.alloc(MAX_METADATA_BYTES);
      const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
      const frontmatter = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(buffer.toString("utf8", 0, bytesRead))?.[1] ?? "";
      const declaredName = frontmatterField(frontmatter, "name");
      const description = frontmatterField(frontmatter, "description")?.slice(0, 300) ?? "";
      return { canonicalPath, declaredName, description };
    } finally {
      await file.close();
    }
  } catch {
    return undefined;
  }
}

async function skillsInRoot(allowedRoot: string, relativeRoot: string, scope: SkillEntry["scope"]): Promise<SkillCandidate[]> {
  const root = await canonicalDirectory(path.join(allowedRoot, relativeRoot));
  if (!root || !isWithin(allowedRoot, root)) return [];
  const directory = await opendir(root).catch(() => undefined);
  if (!directory) return [];
  const candidates: SkillCandidate[] = [];
  let inspected = 0;
  for await (const entry of directory) {
    if (++inspected > MAX_DIRECTORY_ENTRIES || candidates.length >= MAX_SKILLS_PER_ROOT) break;
    if ((!entry.isDirectory() && !entry.isSymbolicLink()) || !typeable(entry.name)) continue;
    const filePath = path.join(root, entry.name, "SKILL.md");
    const metadata = await readSkillMetadata(filePath, root);
    if (!metadata) continue;
    candidates.push({
      entry: { name: entry.name, description: metadata.description, path: filePath, scope, enabled: true },
      canonicalPath: metadata.canonicalPath,
      declaredName: metadata.declaredName,
    });
  }
  return candidates;
}

function uniqueSkills(candidates: SkillCandidate[]): SkillEntry[] {
  const owners = new Map<string, Set<string>>();
  for (const { entry, declaredName, canonicalPath } of candidates) {
    for (const name of [entry.name, declaredName]) {
      if (!name) continue;
      const paths = owners.get(name) ?? new Set<string>();
      paths.add(canonicalPath);
      owners.set(name, paths);
    }
  }
  const claimed = new Set<string>();
  return candidates.flatMap(({ entry, canonicalPath }) => {
    if (owners.get(entry.name)?.size !== 1 || claimed.has(canonicalPath)) return [];
    claimed.add(canonicalPath);
    return [entry];
  }).sort((first, second) => first.name.localeCompare(second.name));
}

// The gateway passes one canonical workspace directory. Do not walk its parents:
// a separately authorized subdirectory or managed worktree owns only its own catalog.
export async function listSkills(raw: unknown) {
  const params = raw && typeof raw === "object" ? raw as Record<string, unknown> : {};
  const cwd = Array.isArray(params.cwds) && params.cwds.length === 1 && typeof params.cwds[0] === "string"
    ? params.cwds[0].trim() : "";
  if (!cwd || !path.isAbsolute(cwd)) throw RpcError.invalidParams("skills/list.cwds 必须包含一个绝对工作区路径");
  if (params.forceReload !== undefined && typeof params.forceReload !== "boolean") {
    throw RpcError.invalidParams("skills/list.forceReload 必须为布尔值");
  }
  const workspace = await canonicalDirectory(cwd);
  if (!workspace || path.relative(cwd, workspace) !== "") {
    throw RpcError.invalidParams("skills/list.cwds 必须是已解析的工作区目录");
  }
  const user = await canonicalDirectory(claudeConfigDir());
  const commandDirectories = (await Promise.all(claudeCommandRoots(user, [workspace]).map(async ({ base, directory }) => {
    const resolved = await canonicalDirectory(directory);
    return resolved && isWithin(base, resolved) ? resolved : undefined;
  }))).filter((directory) => directory !== undefined);
  // Read metadata on each request, including forceReload. This never starts Claude Code.
  const [userSkills, projectSkills] = await Promise.all([
    user ? skillsInRoot(user, "skills", "user") : Promise.resolve([]),
    skillsInRoot(workspace, path.join(".claude", "skills"), "repo"),
  ]);
  const skills: SkillEntry[] = [];
  for (const skill of uniqueSkills([...userSkills, ...projectSkills])) {
    // Probe only the exact name and treat a symlink as a collision without following its target.
    const collisions = await Promise.all(commandDirectories.map((directory) =>
      lstat(claudeCommandPath(directory, skill.name)).then(() => true, () => false),
    ));
    if (!collisions.includes(true)) skills.push(skill);
  }
  return { data: [{ cwd, skills, errors: [] }] };
}
