// What the scripts share. Some run before anything is installed, so this imports only Node's own modules.
import { execFileSync } from "node:child_process";

export const SHA_RE = /^[0-9a-f]{40}$/u;
/** A stable version, without the tag's `v`. */
export const SEMVER_RE = /^\d+\.\d+\.\d+$/u;
/** The site's pin of a design release, in site/package.json. */
export const DESIGN_PIN_RE = /^github:xenonbrowser\/design#([0-9a-f]{40})$/u;

// Text comes back trimmed. Pass `encoding: "buffer"` for exact bytes.
const command = (name) => (args, options) => {
  const output = execFileSync(name, args, { encoding: "utf8", maxBuffer: 1 << 28, ...options });
  return typeof output === "string" ? output.trim() : output;
};
export const git = command("git");
export const gh = command("gh");
