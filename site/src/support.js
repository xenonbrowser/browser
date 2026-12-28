// Support report form handler for xenonbrowser.com/support.
// Posts an unverified, text-only report to POST <intakeOrigin>/v1/apps/xenon/feedback.

const kinds = {
  bug: "bug",
  "broken-site": "bug",
  feature: "feature",
  other: "other",
};
const installKey = "xenon.installId";
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu;

// A page can still retry a report when the browser denies session storage.
let fallbackId;
function installId(storage, randomUUID) {
  try {
    if (storage) {
      const saved = storage.getItem(installKey);
      if (saved && uuidPattern.test(saved)) return saved;
      const id = randomUUID();
      storage.setItem(installKey, id);
      return id;
    }
  } catch {
    // Storage can be readable but refuse writes.
  }
  return fallbackId ??= randomUUID();
}

export function formatBody(fields) {
  const rawMessage = String(fields.message ?? "").trim();
  const site = String(fields.site ?? "").trim();
  const headerLines = [];
  if (fields.kind === "broken-site") headerLines.push("Category: Broken site");
  if (site) headerLines.push(`Affected site: ${site}`);
  if (headerLines.length === 0) return rawMessage;
  return `${headerLines.join("\n")}\n\n${rawMessage}`;
}

export async function send(fields, { origin, fetch, storage, randomUUID }) {
  if (fields.website) return { status: "sent" };
  const title = String(fields.title ?? "").trim();
  const rawMessage = String(fields.message ?? "").trim();
  if (!title || !rawMessage) return { status: "incomplete" };

  const trimmedOrigin = String(origin ?? "").trim();
  if (!trimmedOrigin) return { status: "unconfigured" };

  if (fields.aiConsent !== "on") return { status: "permission-required" };

  const report = {
    requestId: randomUUID(),
    installId: installId(storage, randomUUID),
    kind: kinds[fields.kind] ?? "other",
    title,
    body: formatBody(fields),
    client: { platform: "web" },
  };

  let response;
  try {
    response = await fetch(new URL("/v1/apps/xenon/feedback", trimmedOrigin), {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(report),
    });
  } catch {
    return { status: "unavailable" };
  }

  if (response.status === 202) {
    return { status: "sent", reference: await reportReference(response) };
  }
  if (response.status === 429) {
    const seconds = Number.parseInt(response.headers.get("retry-after") ?? "", 10);
    return { status: "rate-limited", retryAfter: seconds > 0 ? seconds : null };
  }
  return { status: "unavailable" };
}

async function reportReference(response) {
  try {
    const { reportId } = await response.json();
    return typeof reportId === "string" && reportId ? reportId.slice(0, 8) : null;
  } catch {
    return null;
  }
}

function waitDuration(seconds) {
  const [amount, unit] =
    seconds < 60
      ? [seconds, "second"]
      : seconds < 3_600
        ? [Math.ceil(seconds / 60), "minute"]
        : [Math.ceil(seconds / 3_600), "hour"];
  return `${amount} ${unit}${amount === 1 ? "" : "s"}`;
}

export function message(outcome) {
  switch (outcome.status) {
    case "sent":
      return outcome.reference ? `Report sent. Reference ${outcome.reference}.` : "Report sent.";
    case "permission-required":
      return "Allow AI triage for this report before sending.";
    case "incomplete":
      return "Add a title and details.";
    case "unconfigured":
      return "Web reports are not enabled yet. Use GitHub Issues above.";
    case "rate-limited":
      return outcome.retryAfter
        ? `Too many reports from this connection. Try again in ${waitDuration(outcome.retryAfter)}.`
        : "Too many reports from this connection. Try again later.";
    default:
      return "Reports are unavailable right now. Your message is still here; try again later.";
  }
}

const form = globalThis.document?.querySelector("form[data-intake]");
if (form) {
  try {
    globalThis.localStorage.removeItem(installKey);
  } catch {
    // Older versions saved an ID here. Never read or migrate it.
  }
  const status = form.querySelector(".report-status");
  const button = form.querySelector("button[type=submit]");
  const optOut = form.querySelector(".report-opt-out");
  const configured = Boolean(form.dataset.intake);
  let sending = false;
  function showOutcome(outcome) {
    status.textContent = message(outcome);
    status.dataset.outcome = outcome.status;
  }
  // The fields start disabled in the HTML, so nobody writes a report into a form this script never opens.
  function updateDelivery() {
    for (const control of form.elements) control.disabled = !configured || optOut.open || sending;
  }
  optOut.addEventListener("toggle", updateDelivery);
  globalThis.addEventListener("pageshow", () => {
    optOut.open = false;
    updateDelivery();
  });
  updateDelivery();
  if (!configured) {
    form.prepend(status);
    showOutcome({ status: "unconfigured" });
  }
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    // form.requestSubmit() has no submitter.
    if ((event.submitter && event.submitter !== button) || !configured || optOut.open || sending) return;
    const fields = Object.fromEntries(new FormData(form));
    sending = true;
    updateDelivery();
    status.textContent = "Sending...";
    let storage;
    try {
      storage = globalThis.sessionStorage;
    } catch {
      storage = undefined;
    }
    const outcome = await send({ ...fields, aiConsent: "on" }, {
      origin: form.dataset.intake,
      fetch: (...args) => globalThis.fetch(...args),
      storage,
      randomUUID: () => crypto.randomUUID(),
    });
    showOutcome(outcome);
    if (outcome.status === "sent") form.reset();
    sending = false;
    updateDelivery();
  });
}
