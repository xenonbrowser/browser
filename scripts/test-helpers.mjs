// What the script and site tests share.
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

/** An environment where git reads no configuration of this machine, nor the repository a hook runs in. */
export const gitEnv = { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1",
  GIT_AUTHOR_NAME: "Fixture", GIT_AUTHOR_EMAIL: "fixture@example.com",
  GIT_COMMITTER_NAME: "Fixture", GIT_COMMITTER_EMAIL: "fixture@example.com" };
for (const key of ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"]) delete gitEnv[key];

/** An empty git repository on `main` in a temporary directory, removed when the test ends. */
export function makeTempRepo(t) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-repo-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", args, { cwd: dir, env: gitEnv, encoding: "utf8", stdio: "pipe" }).trim();
  git("init", "-q", "-b", "main");
  // A commit, fetch or push would leave maintenance running in the background, still writing while the test cleans up.
  git("config", "maintenance.auto", "false");
  /** Writes `files`, a map of path to text, commits every change in the repository and returns the commit. */
  const commit = (message, files = {}) => {
    for (const [path, text] of Object.entries(files)) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      writeFileSync(join(dir, path), text);
    }
    git("add", "-A");
    git("commit", "-q", "--allow-empty", "-m", message);
    return git("rev-parse", "HEAD");
  };
  return { dir, git, commit };
}

/** `env` with the stand-in tools in `dir` first on PATH. Every bash script sources BASH_ENV as it starts, and an agent
 * shell's puts this machine's own tools ahead of the stand-ins. */
export function standInEnv(dir, { BASH_ENV, ENV, ...env } = process.env) {
  return { ...env, PATH: dir + ":" + env.PATH };
}

/** A temporary folder for stand-in tools, and `run`, which starts a bash script that finds only them and the system's
 * `tools` it names. No other tool of this machine is on its PATH. When the test ends, the jobs a script left in the
 * background end before the folder goes. */
export function standInShell(t, tools) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-shell-")), system = join(dir, "system"), log = join(dir, "log");
  const groups = [];
  t.after(async () => {
    for (const group of groups) await endGroup(group);
    rmSync(dir, { recursive: true, force: true });
  });
  mkdirSync(system);
  for (const tool of ["bash", ...tools]) {
    const path = ["/usr/bin", "/bin"].map(folder => join(folder, tool)).find(existsSync);
    if (!path) throw new Error(`This system has no ${tool}`);
    symlinkSync(path, join(system, tool));
  }
  const run = async (script, { cwd, env, timeout = 20_000 } = {}) => {
    const output = openSync(log, "w");
    // Its own process group, so the end of the test reaches the jobs the script leaves behind.
    const child = spawn("bash", ["-e", "-c", script], { cwd, timeout, detached: true, stdio: ["ignore", output, output],
      env: { ...standInEnv(dir, { ...process.env, PATH: system }), ...env } });
    closeSync(output);
    if (child.pid) groups.push(child.pid);
    const [code, signal] = await once(child, "exit");
    if (code !== 0) throw new Error(`The script ended with ${signal ?? code}:\n${readFileSync(log, "utf8")}`);
  };
  return { dir, run };
}

async function endGroup(id) {
  for (let attempt = 0; attempt < 500; attempt++) {
    // macOS answers EPERM while an ended process still waits to be collected.
    try { process.kill(-id, "SIGKILL"); } catch (error) { if (error.code === "ESRCH") return; }
    await delay(10);
  }
  throw new Error("A background job outlived its test");
}
