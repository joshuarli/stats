import test from "node:test";
import assert from "node:assert/strict";
import { truncateUtf8 } from "../../src/observe/core/model.ts";
import { parseStack } from "../../src/observe/core/stack.ts";

await test("stack frames from production, bundled, and local stacks normalize to stable files", () => {
  assert.deepEqual(parseStack("    at failB (../../../../../../src/index.ts:15:13)\n    at Store.fetch (../../../../../../src/index.ts:36:34)"), [
    { fn: "failB", file: "src/index.ts", line: 15, column: 13 },
    { fn: "Store.fetch", file: "src/index.ts", line: 36, column: 34 }
  ]);
  assert.deepEqual(parseStack("AppError: cause\n    at failA (index.js:183:27)\n    at Object.fetch (index.js:1130:15)").map(frame => [frame.fn, frame.file]), [["failA", "index.js"], ["fetch", "index.js"]]);
  assert.deepEqual(parseStack("    at deepThrow (file:///Users/someone/project/src/producer.mjs:9:27)\n    at async node:internal/run:1:1")[0],
    { fn: "deepThrow", file: "src/producer.mjs", line: 9, column: 27 });
});

await test("utf-8 truncation never splits a character", () => {
  assert.equal(truncateUtf8("aé😀b", 1), "a");
  assert.equal(truncateUtf8("aé😀b", 2), "a");
  assert.equal(truncateUtf8("aé😀b", 3), "aé");
  assert.equal(truncateUtf8("aé😀b", 6), "aé");
  assert.equal(truncateUtf8("aé😀b", 7), "aé😀");
});
