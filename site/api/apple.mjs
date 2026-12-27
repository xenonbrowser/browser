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
    if (process.env.XENON_PUBLIC_FEED) return new Response(null, { status: 410 });
    if (request.method !== "POST") return new Response(null, { status: 405 });
    const secret = process.env.APPLE_WEBHOOK_SECRET;
    const signature = request.headers.get("x-apple-signature")?.match(/^hmacsha256=([a-fA-F0-9]{64})$/u);
    if (!secret || !signature) return new Response(null, { status: 401 });
    const bytes = await readBody(request);
    if (!bytes) return new Response(null, { status: 413 });
    const digest = createHmac("sha256", secret).update(bytes).digest();
    if (!timingSafeEqual(digest, Buffer.from(signature[1], "hex"))) return new Response(null, { status: 401 });
    let data;
    try {
      data = JSON.parse(bytes).data;
    } catch {
      return new Response(null, { status: 400 });
    }
    const instance = data?.relationships?.instance?.data;
    if (!instance?.id || !events.has(data?.type) || events.get(data.type) !== instance.type) {
      return new Response(null, { status: 204 });
    }
    const token = process.env.CHANGELOG_DISPATCH_TOKEN;
    if (!token) return new Response(null, { status: 503 });
    const response = await fetch(`https://api.github.com/repos/${REPO}/actions/workflows/distribution.yml/dispatches`, {
      method: "POST",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: "Bearer " + token,
        "Content-Type": "application/json",
        "User-Agent": "xenonbrowser-site-webhook",
      },
      body: JSON.stringify({ ref: "main", inputs: { dry_run: false } }),
      signal: AbortSignal.timeout(10_000),
    }).catch(() => null); // No answer in time, or no connection.
    return new Response(null, { status: response?.ok ? 202 : 502 });
  },
};
