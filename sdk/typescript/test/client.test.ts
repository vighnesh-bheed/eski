import assert from "node:assert/strict";
import { afterEach, beforeEach, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { inspect } from "node:util";
import * as eski from "eski";
import { control, options, settings } from "./support.ts";

const ALICE = { label: "INTERNAL", owner: "alice" };
const BOB = { label: "INTERNAL", owner: "bob" };
const opened: { destroy(): void }[] = [];

async function open(login: string, extra: Partial<eski.EskiOptions> = {}): Promise<eski.Eski> {
  const client = eski.createEski({ ...options({ login }), ...extra });
  opened.push(client);
  await client.connect();
  return client;
}
const code = (wanted: eski.ErrorCode) => (error: unknown) => eski.errorCode(error) === wanted;

beforeEach(async () => control("reset"));
afterEach(() => { for (const client of opened.splice(0)) client.destroy(); });

test("typed commands, modules and options keep the scope", async () => {
  const db = await open("pooled");
  await eski.runInScope(ALICE, async () => {
    await db.set("k", "alice");
    await db.json.set("doc:1", "$", { kind: "note" });
    assert.deepEqual(await db.json.get("doc:1"), { kind: "note" });
    assert.equal(await db.withAbortSignal(new AbortController().signal).get("k"), "alice");
    assert.ok(Buffer.isBuffer(await db.withTypeMapping({ 36: Buffer }).get("k")));
    assert.deepEqual(await db.withCommandOptions({ timeout: 1000 }).multi().get("k").exec(), ["alice"]);
  });
  await eski.runInScope(BOB, async () => {
    assert.equal(await db.get("k"), null);
    assert.equal(await db.withCommandOptions({ timeout: 1000 }).get("k"), null);
    assert.equal(await db.json.get("doc:1"), null);
  });
  await assert.rejects(db.withCommandOptions({ timeout: 1000 }).get("k"), code("scope_missing"));
  await assert.rejects(db.json.get("doc:1"), code("scope_missing"));
});

test("a leaked connection keeps following the caller", async () => {
  const db = await open("pooled", { pool: { maximum: 1 } });
  let leaked: { get(key: string): Promise<unknown> } | undefined;
  await eski.runInScope(ALICE, () => db.execute(async (client) => { leaked = client; await client.set("k", "alice"); }));
  await eski.runInScope(BOB, async () => {
    await db.set("k", "bob");
    await assert.rejects(async () => leaked?.get("k"), code("scope_missing"));
  });
  await assert.rejects(async () => leaked?.get("k"), code("scope_missing"));
});

test("a pooled connection refuses state changes", async () => {
  const db = await open("pooled");
  await eski.runInScope(ALICE, () => db.execute(async (client) => {
    await client.set("k", "alice");
    assert.throws(() => client.subscribe("news", () => undefined), code("command_refused"));
    assert.throws(() => client.quit(), code("command_refused"));
    await assert.rejects(async () => client.select(1), code("command_refused"));
    await assert.rejects(async () => client.sendCommand(["LABEL AS OWNER bob GET", "k"]), code("command_refused"));
    await assert.rejects(async () => client.multi().select(1).get("k").exec(), code("command_refused"));
    assert.equal(await client.get("k"), "alice");
  }));
  await eski.runInScope(ALICE, async () => {
    await assert.rejects(db.sendCommand([Buffer.from("auth"), "bob", "x"]), code("command_refused"));
    await assert.rejects(db.sendCommand([" label  as", "x"]), code("command_refused"));
    await assert.rejects(db.sendCommand([7 as unknown as string]), code("command_refused"));
  });
});

test("work keeps the scope it started in", async () => {
  const db = await open("pooled");
  let release: () => void = () => undefined;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const later = eski.runInScope(ALICE, async () => { await db.set("k", "alice"); await gate; return db.get("k"); });
  await eski.runInScope(BOB, async () => { release(); assert.equal(await later, "alice"); assert.equal(await db.get("k"), null); });
  assert.throws(() => eski.runInScope(ALICE, () => eski.runInScope(BOB, () => undefined)), code("scope_conflict"));
  const bound = db.bind(ALICE);
  assert.throws(() => bound.bind(BOB), code("scope_conflict"));
});

test("a fixed login follows one owner and can subscribe", async () => {
  const alice = await open("alice", { fixedOwner: "alice" });
  const bob = await open("bob", { fixedOwner: "bob" });
  const heard: string[] = [];
  const own = await alice.createSubscriber();
  const other = await bob.createSubscriber();
  await own.subscribe("news", (message) => heard.push(`alice ${message}`));
  await other.subscribe("news", (message) => heard.push(`bob ${message}`));
  assert.equal(await alice.publish("news", "hello"), 1);
  await sleep(100);
  assert.deepEqual(heard, ["alice hello"]);
  await Promise.all([own.close(), other.close()]);
  const db = await open("pooled");
  await assert.rejects(eski.runInScope(ALICE, () => db.createSubscriber()), code("unsupported"));
  await assert.rejects(eski.runInScope(ALICE, () => alice.createSubscriber()), code("unsupported"));
});

test("a lost write is reported and not sent again", async () => {
  const db = (await open("pooled")).bind(ALICE);
  await db.set("n", "0");
  const failed = assert.rejects(db.blPop("never", 5), (error: unknown) =>
    error instanceof eski.EskiError && error.code === "connection_lost" && error.outcomeUnknown);
  await sleep(200);
  await control("drop pooled");
  await failed;
  assert.equal(await db.incr("n"), 1);
});

test("repeated connection losses leave the pool usable", async () => {
  const db = (await open("pooled")).bind(ALICE);
  await db.set("n", "0");
  for (let turn = 1; turn <= 150; turn++) {
    await control("drop pooled");
    assert.equal(await db.get("n"), String(turn - 1));
    assert.equal(await db.incr("n"), turn);
  }
  assert.equal(db.totalClients, 1);
});

test("a watched transaction does not survive a new connection", async () => {
  const db = (await open("pooled")).bind(ALICE);
  await db.set("w", "1");
  await assert.rejects(db.execute(async (client) => {
    await client.watch("w");
    await control("drop pooled");
    await sleep(100);
    return client.multi().set("w", "2").exec();
  }), (error: unknown) => ["transaction_aborted", "connection_lost"].includes(eski.errorCode(error) ?? ""));
  assert.equal(await db.get("w"), "1");
  assert.deepEqual(await db.multi().set("w", "3").exec(), ["OK"]);
});

test("a waiting callback keeps the scope of its caller", async () => {
  const db = await open("pooled");
  const single = await open("pooled", { pool: { maximum: 1 } });
  const owners = Array.from({ length: 30 }, (_, at) => `user${at}`);
  await Promise.all(owners.map((owner) => eski.runInScope({ label: "INTERNAL", owner }, async () => {
    await db.set("k", owner);
    await single.execute(async (client) => {
      assert.equal(eski.currentScope()?.owner, owner);
      assert.equal(await db.get("k"), owner);
      assert.equal(await client.get("k"), owner);
    });
  })));
});

test("a watch ends with the callback", async () => {
  const db = await open("pooled", { pool: { maximum: 1 } });
  await eski.runInScope(ALICE, () => db.execute((client) => client.watch("w")));
  assert.deepEqual(await eski.runInScope(BOB, () => db.multi().set("w", "bob").exec()), ["OK"]);
  await eski.runInScope(ALICE, () => db.execute(async (client) => {
    await client.watch("w");
    await control("drop pooled");
    await sleep(50);
  }));
  await eski.runInScope(ALICE, () => db.set("w", "alice"));
  assert.deepEqual(await eski.runInScope(ALICE, () => db.multi().get("w").exec()), ["alice"]);
});

test("a leased connection refuses another scope", async () => {
  const db = await open("pooled");
  await eski.runInScope(ALICE, () => db.execute(async (client) => {
    await client.set("k", "alice");
    await assert.rejects(eski.runInScope({ ...ALICE, trust: "VETTED" }, async () => client.get("k")), code("scope_conflict"));
    assert.equal(await eski.runInScope(ALICE, async () => client.get("k")), "alice");
  }));
});

test("a changed login is noticed on the next connection", async () => {
  const operator = eski.createEskiAdmin({ ...options({ login: "operator" }), username: "operator", password: settings.logins["operator"] ?? "" });
  opened.push(operator);
  await operator.connect();
  const login = (...rules: string[]) => operator.sendCommand(["ACL", "SETUSER", "moving", "reset", "on", ">moving", "~*", "&*", "+@all", "clearance:*", ...rules]);
  try {
    await login("owner:alice");
    const db = await open("moving", { username: "moving", password: "moving", fixedOwner: "alice" });
    await assert.rejects(db.execute(async (client) => {
      await client.set("k", "alice");
      await login("owner:bob");
      await control("drop moving");
      await sleep(100);
      await client.get("k");
    }), (error: unknown) => ["identity_mismatch", "connection_lost"].includes(eski.errorCode(error) ?? ""));
    await assert.rejects(db.get("k"), code("identity_mismatch"));
    await login("owners:*", "-multi");
    const half = (await open("moving", { username: "moving", password: "moving" })).bind(ALICE);
    await assert.rejects(half.multi().set("a", "1").set("b", "2").exec(), (error: unknown) =>
      error instanceof eski.EskiError && error.code === "permission_denied" && error.outcomeUnknown);
    assert.deepEqual(await half.mGet(["a", "b"]), ["1", "2"]);
  } finally {
    await operator.sendCommand(["ACL", "DELUSER", "moving"]);
  }
});

test("an error of the callback stays what it was", async () => {
  const db = (await open("pooled")).bind(ALICE);
  const foreign = Object.assign(new Error("read ECONNRESET (another service)"), { code: "ECONNRESET" });
  await assert.rejects(db.execute(async (client) => { await client.incr("n"); throw foreign; }), (error: unknown) => error === foreign);
  assert.equal(await db.get("n"), "1");
});

test("a subscriber calls a listener once and stops when its login changes", async () => {
  const operator = eski.createEskiAdmin({ ...options({ login: "operator" }), username: "operator", password: settings.logins["operator"] ?? "" });
  opened.push(operator);
  await operator.connect();
  const login = (...rules: string[]) => operator.sendCommand(["ACL", "SETUSER", "moving", "reset", "on", ">moving", "~*", "&*", "+@all", "clearance:*", ...rules]);
  try {
    await login("owner:alice");
    const db = await open("moving", { username: "moving", password: "moving", fixedOwner: "alice" });
    const alice = await open("alice", { fixedOwner: "alice" });
    const bob = await open("bob", { fixedOwner: "bob" });
    const own = await db.createSubscriber();
    const heard: string[] = [];
    const listener = (message: string) => { heard.push(message); };
    await own.subscribe("news", listener);
    await own.subscribe("news", listener);
    await alice.publish("news", "one");
    await sleep(100);
    await control("drop moving");
    await sleep(300);
    await alice.publish("news", "two");
    await sleep(100);
    assert.deepEqual(heard, ["one", "two"]);
    await login("owner:bob");
    await control("drop moving");
    for (let turn = 0; turn < 60; turn++) { await bob.publish("news", "of bob"); await sleep(5); }
    assert.deepEqual(heard, ["one", "two"]);
    await assert.rejects(Promise.race([own.subscribe("more", listener), sleep(3000)]), code("identity_mismatch"));
    await own.close();
  } finally {
    await operator.sendCommand(["ACL", "DELUSER", "moving"]);
  }
});

test("a full queue and a busy pool are reported with a code", async () => {
  const db = (await open("pooled", { commandsQueueMaxLength: 4, pool: { maximum: 1, acquireTimeout: 100 } })).bind(ALICE);
  const batch = db.multi();
  for (let at = 0; at < 12; at++) batch.set(`q${at}`, "1");
  await assert.rejects(batch.execAsPipeline(), (error: unknown) => error instanceof eski.EskiError && error.code === "timeout" && error.outcomeUnknown);
  const busy = db.execute(() => sleep(400));
  await assert.rejects(db.get("k"), (error: unknown) => error instanceof eski.EskiError && error.code === "timeout" && !error.outcomeUnknown);
  await busy;
});

test("an unreachable server is a certain failure", async () => {
  const db = eski.createEski({ socket: { host: "127.0.0.1", port: 1, reconnectStrategy: false } });
  await assert.rejects(db.connect(), (error: unknown) => error instanceof eski.EskiError && error.code === "connection_lost" && !error.outcomeUnknown);
});

test("options that would break the scope are named", () => {
  for (const name of ["clientSideCache", "credentialsProvider", "keyPrefix", "scripts", "RESP"]) {
    assert.throws(() => eski.createEski({ [name]: {} } as eski.EskiOptions), (error: unknown) => code("unsupported")(error) && String(error).includes(name));
  }
  assert.throws(() => eski.createEski({ ordinary: true, fixedOwner: "alice" }), code("scope_conflict"));
  assert.throws(() => eski.createEski({ pool: { clientSideCache: {} } } as unknown as eski.EskiOptions), code("unsupported"));
  assert.throws(() => eski.createEski({ url: "redis://app:SECRET@bad host:1" }), (error: unknown) =>
    code("unsupported")(error) && !inspect(error, { depth: 9, showHidden: true }).includes("SECRET"));
});

test("ranked ids keep their order when they look like numbers", async () => {
  const db = (await open("pooled")).bind(ALICE);
  await db.vectors.add("vec", "10", [1, 0]);
  await db.vectors.add("vec", "2", [0.8, 0.6]);
  await db.vectors.add("vec", "1", [0, 1]);
  assert.deepEqual((await db.vectors.similar("vec", [1, 0])).map(({ id }) => id), ["10", "2", "1"]);
});

test("tokens are formatted as the server expects", async () => {
  const given = settings.tokens["alice"];
  assert.ok(given);
  const statement = eski.tokenStatement(ALICE, { audience: settings.tokens.audience, expires: 4102444800000 });
  assert.equal(statement.toString(), given.statement);
  assert.equal(eski.encodeToken(statement, Buffer.from(given.signature, "hex")), given.token);
  const scope = new eski.Scope({ token: given.token });
  assert.ok(!JSON.stringify(scope).includes(given.token));
  const db = await open("signed");
  assert.equal((await eski.runInScope(scope, () => db.whoami())).owner, "alice");
});
