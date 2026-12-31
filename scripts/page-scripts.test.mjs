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
  const context = vm.createContext({
    Uint32Array,
    crypto: {
      getRandomValues(target) {
        target.set([1, 2, 3, 4]);
        return target;
      },
    },
    HTMLMediaElement: FakeMediaElement,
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
  assert.deepEqual(Object.keys(messages[0]).sort(), ["active", "frame"]);
  assert.equal(messages[0].active, true);
  assert.equal(JSON.stringify(messages).includes(secret), false);

  // Additional keystrokes and change events must not emit duplicate messages.
  dispatch("input", retargeted);
  dispatch("change", retargeted);
  const textarea = { isContentEditable: false, value: secret, matches: selector => selector.includes("textarea") };
  dispatch("input", { target: textarea, data: secret, composedPath: () => [textarea] });
  assert.equal(messages.length, 1);

  // Navigating away clears protection; bfcache restoration restores it once.
  dispatch("pagehide");
  assert.deepEqual(messages[1], { frame: messages[0].frame, active: false });
  dispatch("pageshow");
  assert.deepEqual(messages[2], { frame: messages[0].frame, active: true });
  assert.equal(messages.length, 3);
});
