import { expect, test } from "bun:test";
import { turns } from "./learning.js";
test("transcript extraction drops tools, bots, prompt echoes and secrets and preserves distinct repeats", () => {
  const input = [
    { role: "user", content: "ok" },
    { role: "user", content: "ok" },
    { role: "assistant", content: [{ type: "text", text: "yes" }] },
    { role: "user", isBot: true, content: "no" },
    { role: "tool", content: "ignore" },
    { role: "user", content: "<quiximind>hi" },
    { role: "assistant", content: "api_key=secret" },
  ];
  const result = turns(input);
  expect(result.map((m) => m.text)).toEqual(["ok", "ok", "yes"]);
  expect(new Set(result.map((m) => m.message_id)).size).toBe(3);
  expect(turns(input)).toEqual(result);
});
import { Reviewer } from "./learning.js";
test("review verifies literal owner excerpts and respects cursor, interval and cap", async () => {
  const r = new Reviewer(2, 1);
  const input = turns([
    { role: "user", content: "I prefer tea" },
    { role: "assistant", content: "I prefer coffee" },
    { role: "user", content: "noted" },
  ]);
  const saved: any[] = [];
  const run = (n: number) =>
    r.review(
      "one",
      input.slice(0, n),
      false,
      async () =>
        JSON.stringify(
          ["I prefer tea", "I prefer coffee", "made up"].map((quote) => ({ kind: "preference", quote })),
        ),
      async (data) => saved.push(data),
    );
  await run(2);
  expect(saved).toHaveLength(0);
  await run(3);
  await run(3);
  expect(saved).toHaveLength(1);
  expect(saved[0].verified_quotes).toEqual(["I prefer tea"]);
});
