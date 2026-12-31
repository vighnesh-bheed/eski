import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { test } from "node:test";
import * as eski from "eski";
import { control, options, settings } from "./support.ts";

const readme = new URL("../README.md", import.meta.url);

test("the examples of the README run", { skip: !existsSync(readme) }, async () => {
  await control("reset");
  const blocks = [...readFileSync(readme, "utf8").matchAll(/```ts\n(.*?)```/gs)].map((match) => match[1] ?? "");
  assert.equal(blocks.length, 6);
  const curator = eski.createEski(options({ login: "curator" }));
  await curator.connect();
  const passwords = Object.fromEntries(Object.entries({ ...settings.logins, app: settings.logins["pooled"] }));
  const body = blocks.join("\n").replace(/^import .*$/gm, "").replace("const alice = createEski(", "const fixed = createEski(")
    .replace(/username: "(\w+)", password/g, (_, login: string) => `username: "${login === "app" ? "pooled" : login}", password: ${JSON.stringify(passwords[login])}`)
    .replaceAll("6399", String(settings.port));
  const shown: unknown[][] = [];
  const console = { log: (...words: unknown[]) => shown.push(words), assert: (value: boolean) => assert.ok(value) };
  const Program = Object.getPrototypeOf(async () => undefined).constructor as new (...text: string[]) => (...given: unknown[]) => Promise<unknown>;
  const program = new Program("createEski", "createEskiAdmin", "runInScope", "curator", "console", `${body}\nreturn [db, admin];`);
  const opened = (await program(eski.createEski, eski.createEskiAdmin, eski.runInScope, curator, console)) as { close(): Promise<void> }[];
  assert.equal(shown[0]?.[0], "mem:1");
  assert.equal(shown[0]?.[2], "refund ticket for a lamp");
  for (const client of [curator, ...opened]) await client.close();
});
