import { createHmac, timingSafeEqual } from "node:crypto";
import { REPO } from "../repository.mjs";

// App Store Connect signs the original bytes. No delivery fields are forwarded
// to the workflow or used to select a branch, build, version or distribution.
const events = new Map([
  ["buildBetaDetailExternalBuildStateUpdated", "buildBetaDetails"],
  ["appStoreVersionAppVersionStateUpdated", "appStoreVersions"],
]);

// Apple's notifications are a few hundred bytes. Anyone can post here, so the limit holds before the signature check.
const BODY_LIMIT = 64 * 1024;
const FRESHNESS_MS = 5 * 60 * 1000;

function reply(status) {
  const headers = { "Cache-Control": "no-store" };
  if (status === 405) headers.Allow = "POST";
  return new Response(null, { status, headers });
}

/** The request's body, or null once it passes BODY_LIMIT, whether or not the sender declared its length. */
async function readBody(request) {
  if (Number(request.headers.get("content-length")) > BODY_LIMIT) return null;
  const chunks = [];
  let size = 0;
  for await (const chunk of request.body ?? []) {
    size += chunk.byteLength;
    if (size > BODY_LIMIT) return null;
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

export default {
  async fetch(request) {
    if (process.env.XENON_PUBLIC_FEED) return reply(410);
    if (request.method !== "POST") return reply(405);
    const secret = process.env.APPLE_WEBHOOK_SECRET;
    const signature = request.headers.get("x-apple-signature")?.match(/^hmacsha256=([a-fA-F0-9]{64})$/u);
    if (!secret || !signature) return reply(401);
    const bytes = await readBody(request);
    if (!bytes) return reply(413);
    const digest = createHmac("sha256", secret).update(bytes).digest();
    if (!timingSafeEqual(digest, Buffer.from(signature[1], "hex"))) return reply(401);
    let data;
    try {
      data = JSON.parse(bytes).data;
    } catch {
      return reply(400);
    }
    const instance = data?.relationships?.instance?.data;
    if (!instance?.id || !events.has(data?.type) || events.get(data.type) !== instance.type) {
      return reply(204);
    }
    // Both distribution event types carry the state change time in the signed attributes.
    const timestamp = data.attributes?.timestamp;
    const time = typeof timestamp === "string" && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/u.test(timestamp)
      ? Date.parse(timestamp) : NaN;
    if (!Number.isFinite(time) || Math.abs(Date.now() - time) > FRESHNESS_MS) return reply(400);
    const token = process.env.CHANGELOG_DISPATCH_TOKEN;
    if (!token) return reply(503);
    const response = await fetch(`https://api.github.com/repos/${REPO}/actions/workflows/distribution.yml/dispatches`, {
      method: "POST",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: "Bearer " + token,
        "Content-Type": "application/json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "xenonbrowser-site-webhook",
      },
      body: JSON.stringify({ ref: "main", inputs: { dry_run: false } }),
      signal: AbortSignal.timeout(10_000),
    }).catch(() => null); // No answer in time, or no connection.
    return reply(response?.ok ? 202 : 502);
  },
};
