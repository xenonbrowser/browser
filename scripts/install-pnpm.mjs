// Downloads the pnpm that pnpm-lock.yaml pins, checks it against the integrity there and runs it with the given
// arguments. Vercel runs this before anything is installed, so it imports only Node's own modules.
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

async function download(url, attempts = 3) {
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(60_000) });
    if (!response.ok) throw new Error(`GET ${url}: ${response.status}`);
    return Buffer.from(await response.arrayBuffer());
  } catch (error) {
    if (attempts === 1) throw error;
    return download(url, attempts - 1);
  }
}

async function main() {
  const lock = readFileSync(new URL("../pnpm-lock.yaml", import.meta.url), "utf8");
  const version = lock.match(/^    packageManagerDependencies:\n      pnpm:\n        specifier: .+\n        version: (\d+\.\d+\.\d+)$/mu)?.[1];
  if (!version) throw new Error("pnpm-lock.yaml pins no pnpm version");
  const musl = process.platform === "linux" && !process.report.getReport().header.glibcVersionRuntime;
  const name = `@pnpm/exe.${process.platform}-${process.arch}${musl ? "-musl" : ""}`;
  const entry = `  '${name}@${version}':\n    resolution: {integrity: `;
  const integrity = lock.split(entry)[1]?.match(/^sha512-[A-Za-z0-9+/]{86}==(?=\})/u)?.[0];
  if (!integrity) throw new Error(`pnpm-lock.yaml has no integrity for ${name}@${version}`);

  const url = `https://registry.npmjs.org/${name}/-/${name.split("/")[1]}-${version}.tgz`;
  const tarball = await download(url);
  const actual = "sha512-" + createHash("sha512").update(tarball).digest("base64");
  if (actual !== integrity) throw new Error(`${url} does not match pnpm-lock.yaml: got ${actual}, expected ${integrity}`);
  console.log(`pnpm ${version} (${name}) matches pnpm-lock.yaml`);

  const dir = mkdtempSync(join(tmpdir(), "pnpm-"));
  try {
    execFileSync("tar", ["-xzf", "-", "-C", dir, "package/pnpm"], { input: tarball });
    const { status, error } = spawnSync(join(dir, "package/pnpm"), process.argv.slice(2), { stdio: "inherit" });
    if (error) throw error;
    return status ?? 1;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

main().then(code => { process.exitCode = code; }, error => {
  console.error(error.message);
  process.exitCode = 1;
});
