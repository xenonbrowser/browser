// The protected reconciliation job replaces one public object atomically.
// A retry after a successful PUT still repairs a missed deployment.
import { isDeepStrictEqual } from "node:util";
import { publicFeed } from "../../site/changelog.mjs";

export async function publishFeed({ XENON_PUBLIC_FEED: url, PUBLIC_FEED_WRITE_TOKEN: token }, feed) {
  if (!token) throw new Error("Missing public feed writer");
  const current = await publicFeed(url, { allowMissing: true });
  const body = JSON.stringify(feed);
  const expected = JSON.parse(body);
  if (isDeepStrictEqual(current, expected)) return;
  const response = await fetch(url, { method: "PUT", redirect: "error", signal: AbortSignal.timeout(30000),
    headers: { authorization: "Bearer " + token, "content-type": "application/json" }, body });
  if (!response.ok || !isDeepStrictEqual(await publicFeed(url), expected)) throw new Error("Cannot verify public feed update");
}

// Run beside the scheduler, outside the website and GitHub Actions. A refresh
// is only a hint. Pipeline sends one on every reconnect. The same schedule
// also runs independently for missed events, expiry and availability changes.
export async function listen({ PIPELINE_ORIGIN: origin, PIPELINE_CHANGELOG: slug, PIPELINE_SCHEDULE: schedule,
  PIPELINE_TRIGGER_TOKEN: token }) {
  if (!token || !origin?.startsWith("https://") || new URL(origin).origin !== origin ||
      !/^[a-z][a-z0-9-]{0,62}$/u.test(slug ?? "") || !/^[\w-]+$/u.test(schedule ?? "")) {
    throw new Error("Configure Pipeline feed and refresh schedule");
  }
  const url = origin + "/changelog/v1/" + slug;
  const stream = new EventSource(url + "/events");
  let pending = false, running = false, etag;
  stream.addEventListener("refresh", async () => {
    pending = true;
    if (running) return;
    running = true;
    try {
      while (pending) {
        pending = false;
        const feed = await fetch(url, { headers: etag ? { "If-None-Match": etag } : {},
          redirect: "error", signal: AbortSignal.timeout(15000) });
        if (feed.status === 304) continue;
        if (!feed.ok || (await feed.json()).schema !== 1) throw new Error("Unavailable feed");
        const response = await fetch(origin + "/api/schedules/" + schedule + "/trigger", { method: "POST",
          redirect: "error", headers: { authorization: "Bearer " + token }, signal: AbortSignal.timeout(30000) });
        if (!response.ok) throw new Error("Refresh refused");
        etag = feed.headers.get("etag");
      }
    } catch {
      console.warn("Refresh unavailable. Retaining the last deployment until the next reconciliation.");
    } finally {
      running = false;
    }
  });
  stream.onerror = () => {
    if (stream.readyState === EventSource.CLOSED) {
      console.error("Public feed closed. Restart the listener.");
      process.exitCode = 1;
    }
  };
}
