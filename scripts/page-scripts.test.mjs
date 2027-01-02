import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { globSync, readFileSync } from "node:fs";
import { basename } from "node:path";
import { test } from "node:test";
import vm from "node:vm";

for (const [bundle, folder] of Object.entries({ app: "XenonApp/Resources/PageScripts", core: "Core/Sources/XenonCore/Resources/PageScripts" })) {
  const files = globSync(folder + "/*.js").sort();

  // PageScripts.call puts parentheses around a script, so a statement or a closing semicolon breaks it too.
  for (const file of files) test(file + " is one valid expression", () => {
    const { status, stderr } = spawnSync(process.execPath, ["--check", "-"], { input: `(${readFileSync(file, "utf8")})`, encoding: "utf8" });
    assert.equal(status, 0, file + ": " + stderr);
  });

  // The app stops at a call for a script its bundle does not have.
  test("Swift calls each script in " + folder + " and no other", () => {
    const swift = globSync(["XenonApp/**/*.swift", "Core/Sources/**/*.swift"]).map(file => readFileSync(file, "utf8")).join("\n");
    const called = [...swift.matchAll(new RegExp(`\\bPageScripts\\.${bundle}\\.call\\(\\s*"(\\w+)"`, "g"))].map(([, name]) => name);
    assert.deepEqual([...new Set(called)].sort(), files.map(file => basename(file, ".js")));
  });
}

test("PageActivity reports retargeted closed-shadow edits once without field text and resets on pagehide", () => {
  const listeners = new Map();
  const messages = [];
  class FakeMediaElement {}
  class FakeVideoElement extends FakeMediaElement {}
  let sight;
  const observed = new Set();
  class FakeIntersectionObserver {
    constructor(callback) { sight = callback; }
    observe(target) { observed.add(target); }
    unobserve(target) { observed.delete(target); }
  }
  const context = vm.createContext({
    Uint32Array,
    crypto: {
      getRandomValues(target) {
        target.set([1, 2, 3, 4]);
        return target;
      },
    },
    HTMLMediaElement: FakeMediaElement,
    HTMLVideoElement: FakeVideoElement,
    IntersectionObserver: FakeIntersectionObserver,
    webkit: {
      messageHandlers: {
        xenonField: {
          postMessage(message) {
            messages.push(structuredClone(message));
          },
        },
      },
    },
    addEventListener(name, listener) {
      const list = listeners.get(name) ?? [];
      list.push(listener);
      listeners.set(name, list);
    },
  });
  vm.runInContext(`(${readFileSync("XenonApp/Resources/PageScripts/PageActivity.js", "utf8")})()`, context);
  const dispatch = (name, event = {}) => {
    for (const listener of listeners.get(name) ?? []) listener(event);
  };

  const secret = "private-draft-text";
  const host = { isContentEditable: false, value: secret, matches: () => false };
  const retargeted = { target: host, data: secret, composedPath: () => [host] };
  dispatch("input", retargeted);
  assert.equal(messages.length, 1);
  assert.deepEqual(messages[0], { frame: messages[0].frame, active: true, watching: false });
  assert.equal(JSON.stringify(messages).includes(secret), false);

  // Additional keystrokes and change events must not emit duplicate messages.
  dispatch("input", retargeted);
  dispatch("change", retargeted);
  const textarea = { isContentEditable: false, value: secret, matches: selector => selector.includes("textarea") };
  dispatch("input", { target: textarea, data: secret, composedPath: () => [textarea] });
  assert.equal(messages.length, 1);

  // Navigating away clears protection; bfcache restoration restores it once.
  dispatch("pagehide");
  assert.deepEqual(messages[1], { frame: messages[0].frame, active: false, watching: false });
  dispatch("pageshow");
  assert.deepEqual(messages[2], { frame: messages[0].frame, active: true, watching: false });
  assert.equal(messages.length, 3);

  // A silent loop is decoration, and a video that is off screen or only heard has nothing to watch.
  const video = Object.assign(new FakeVideoElement(), { paused: false, ended: false, muted: true, loop: true, controls: false });
  const see = isIntersecting => {
    assert.ok(observed.has(video));
    sight([{ target: video, isIntersecting }]);
  };
  dispatch("play", { target: Object.assign(new FakeMediaElement(), { paused: false, ended: false }) });
  dispatch("play", { target: video });
  see(true);
  see(false);
  video.muted = false;
  dispatch("volumechange", { target: video });
  assert.equal(messages.length, 3);
  see(true);
  assert.deepEqual(messages[3], { frame: messages[0].frame, active: true, watching: true });
  video.paused = true;
  dispatch("pause", { target: video });
  assert.deepEqual(messages[4], { frame: messages[0].frame, active: true, watching: false });
  assert.equal(messages.length, 5);
});
