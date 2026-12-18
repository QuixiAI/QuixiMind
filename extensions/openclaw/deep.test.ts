import { test, expect } from "bun:test";
import { deepRecall } from "./deep";

test("deep recall is bounded, fail-closed and only returns retrieved citations", async () => {
  let calls = 0;
  const ask = async () => '{"action":"recall","query":"alpha"}';
  const read = async () => {
    calls++;
    return [{ id: "a", text: "alpha" }];
  };
  expect(await deepRecall("off", true, "", ask, read)).toEqual([]);
  expect(await deepRecall("auto", false, "", ask, read)).toEqual([]);
  expect(await deepRecall("always", true, "", async () => '{"action":"store","query":"bad"}', read)).toEqual(
    [],
  );
  expect(calls).toBe(0);
  expect(await deepRecall("always", false, "", ask, read)).toEqual([{ id: "a", text: "alpha" }]);
  expect(calls).toBe(3);
  expect(await deepRecall("auto", true, "", async () => new Promise(() => {}), read, 5)).toEqual([]);
});
