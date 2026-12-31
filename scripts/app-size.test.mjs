import assert from "node:assert/strict";
import { test } from "node:test";
import { check } from "./app-size.mjs";

const size = (changes = {}) => ({ filesMB: 40, codeMB: 60, filesCeilingMB: 50, approved: null, ...changes });
const old = "XEN-1: an earlier change";
const agreed = "XEN-2: the owner agreed to 45 MB for offline maps";
const onlyProblem = result => {
  assert.equal(result.problems.length, 1, result.problems.join("\n"));
  return result.problems[0];
};

test("a size within 3% of the recorded one passes, and past half of that it warns before the next change fails", () => {
  for (const measured of [{ filesMB: 40.6, codeMB: 60.9 }, { filesMB: 39.4, codeMB: 59.1 }]) {
    assert.deepEqual(check(measured, size(), size()), { problems: [], warnings: [], next: size(), needsApproval: [] });
  }
  const grown = check({ filesMB: 41, codeMB: 61.5 }, size(), size());
  assert.deepEqual([grown.problems, grown.next], [[], size()]);
  assert.equal(grown.warnings.length, 2);
  assert.match(grown.warnings[0], /^filesMB is 41\.0, 2\.5% above the recorded 40\./);
  assert.match(grown.warnings[1], /^codeMB is 61\.5, 2\.5% above the recorded 60\./);
  // A small downward code drift does not fail past 3%, so it emits no pre-failure warning.
  const shrunk = check({ filesMB: 40, codeMB: 58.5 }, size(), size());
  assert.deepEqual(shrunk, { problems: [], warnings: [], next: size(), needsApproval: [] });
});

test("the 3% and 10% limits themselves pass, and one byte more than 3% fails", () => {
  const recorded = size({ filesMB: 36.2 });
  for (const filesMB of [37.286, 35.114]) assert.deepEqual(check({ filesMB, codeMB: 60 }, recorded, recorded).problems, []);
  for (const filesMB of [37.286001, 35.113999]) onlyProblem(check({ filesMB, codeMB: 60 }, recorded, recorded));
  for (const filesMB of [1, 10, 37, 41]) {
    const risen = size({ filesMB: filesMB * 11 / 10 });
    assert.deepEqual(check({ filesMB: risen.filesMB, codeMB: 60 }, risen, size({ filesMB })).problems, []);
  }
});

for (const [name, measured, problem, recorded] of [
  ["file growth", { filesMB: 41.34, codeMB: 60 }, /^filesMB is 41\.3, 3\.4% above the recorded 40/, { filesMB: 41.3 }],
  ["code growth", { filesMB: 40, codeMB: 62 }, /^codeMB is 62\.0, 3\.3% above the recorded 60/, { codeMB: 62 }],
  ["a file saving", { filesMB: 38, codeMB: 60 }, /^filesMB is 38\.0, 5\.0% below the recorded 40/, { filesMB: 38 }],
]) {
  test(`${name} over 3% fails with the size to record, and passes once recorded`, () => {
    const failed = check(measured, size(), size());
    assert.match(onlyProblem(failed), problem);
    assert.deepEqual(failed.next, size(recorded));
    assert.deepEqual(failed.needsApproval, []);
    assert.deepEqual(check(measured, failed.next, size()).problems, []);
  });
}

test("a code saving over 3% warns with the lower size without failing the merge queue", () => {
  const saved = check({ filesMB: 40, codeMB: 57 }, size(), size());
  assert.deepEqual(saved.problems, []);
  assert.deepEqual(saved.needsApproval, []);
  assert.deepEqual(saved.next, size({ codeMB: 57 }));
  assert.equal(saved.warnings.length, 1);
  assert.match(saved.warnings[0], /^codeMB is 57\.0, 5\.0% below the recorded 60\. Record 57 in \.github\/app-size\.json/);
});

test("a recorded rise over 10% needs an approved value the base does not have", () => {
  const measured = { filesMB: 45, codeMB: 60 };
  const recorded = approved => size({ filesMB: 45, approved });
  assert.match(onlyProblem(check(measured, recorded(null), size())), /^filesMB rises more than 10%, from 40 to 45/);
  assert.match(onlyProblem(check(measured, recorded(old), size({ approved: old }))), /^filesMB rises more than 10%/);
  assert.deepEqual(check(measured, recorded(agreed), size({ approved: old })).problems, []);

  const code = { filesMB: 40, codeMB: 67 };
  assert.match(onlyProblem(check(code, size({ codeMB: 67 }), size())), /^codeMB rises more than 10%, from 60 to 67/);
});

test("growth that will need approval says so before it is recorded, and its placeholder is refused", () => {
  const failed = check({ filesMB: 45, codeMB: 60 }, size(), size());
  assert.match(failed.needsApproval.join(), /^filesMB rises more than 10%, from 40 to 45$/);
  assert.throws(() => check({ filesMB: 45, codeMB: 60 }, failed.next, size()), /approved must name the ticket/);
});

test("files above the ceiling fail until the owner approves a higher one", () => {
  const base = size({ filesMB: 49 });
  const measured = { filesMB: 51, codeMB: 60 };
  const above = check(measured, size({ filesMB: 51 }), base);
  assert.match(onlyProblem(above), /^The recorded filesMB 51 is above the ceiling of 50/);
  assert.equal(above.next.filesCeilingMB, 64);
  assert.match(above.needsApproval.join(), /^filesCeilingMB rises from 50 to 64$/);

  const raised = approved => size({ filesMB: 51, filesCeilingMB: 64, approved });
  assert.match(onlyProblem(check(measured, raised(null), base)), /^filesCeilingMB rises from 50 to 64/);
  assert.deepEqual(check(measured, raised(agreed), base).problems, []);
});

test("without a recorded size in the base, only the measured rules and the ceiling apply", () => {
  assert.deepEqual(check({ filesMB: 40, codeMB: 60 }, size(), null).problems, []);
  assert.match(onlyProblem(check({ filesMB: 42, codeMB: 60 }, size(), null)), /^filesMB is 42\.0/);
  assert.match(onlyProblem(check({ filesMB: 51, codeMB: 60 }, size({ filesMB: 51 }), null)), /above the ceiling/);
});

test("an archive is held to the files rules only", () => {
  const options = { filesOnly: true };
  assert.deepEqual(check({ filesMB: 40, codeMB: 20 }, size(), null, options).problems, []);
  assert.deepEqual(check({ filesMB: 40, codeMB: 20 }, size({ codeMB: 70 }), size(), options).problems, []);
  assert.match(onlyProblem(check({ filesMB: 42, codeMB: 20 }, size(), null, options)), /^filesMB is 42\.0/);
});

test("a recorded size with a missing number is refused", () => {
  assert.throws(() => check({ filesMB: 40, codeMB: 60 }, size({ codeMB: undefined }), null), /codeMB must be a positive number/);
});

test("a gated collection uses its own measured size only when its manifest ships", () => {
  const record = size({ withResource: { name: "Art.json", filesMB: 42 } });
  const included = { filesMB: 42, codeMB: 60, resources: ["Art.json"] };
  const excluded = { filesMB: 40, codeMB: 60, resources: [] };
  assert.deepEqual(check(included, record, size()).problems, []);
  assert.deepEqual(check(excluded, record, null, { filesOnly: true }).problems, []);
  const leaked = check({ ...excluded, filesMB: 42 }, record, null, { filesOnly: true });
  assert.match(onlyProblem(leaked), /above the recorded 40/);
  const growth = check({ ...included, filesMB: 44 }, record, record);
  assert.match(onlyProblem(growth), /above the recorded 42/);
  assert.equal(growth.next.withResource.filesMB, 44);
  assert.equal(growth.next.filesMB, 40);
  assert.match(onlyProblem(check({ ...included, filesMB: 45 },
    size({ withResource: { name: "Art.json", filesMB: 45 } }), size())), /more than 10%/);
});
