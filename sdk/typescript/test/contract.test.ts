import assert from "node:assert/strict";
import { afterEach, beforeEach, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import * as eski from "eski";
import { MultiErrorReply } from "redis";
import { type Json, type Step, cases, control, matches, options, plain, settings } from "./support.ts";

type Client = eski.Eski & eski.EskiAdmin;

class Runner {
  readonly #clients = new Map<string, Client>();
  readonly #opened: Client[] = [];
  readonly #saved = new Map<string, Json>();

  async close(): Promise<void> {
    for (const client of this.#opened) client.destroy();
  }

  #resolve(value: Json): any {
    if (Array.isArray(value)) return value.map((item) => this.#resolve(item));
    if (value === null || typeof value !== "object") return value;
    if ("$" in value) return this.#saved.get(value["$"] as string);
    if ("$token" in value) return settings.tokens[value["$token"] as string]?.token;
    return Object.fromEntries(Object.entries(value).map(([name, item]) => [name, this.#resolve(item)]));
  }

  async steps(steps: Step[]): Promise<void> {
    for (const step of steps) await this.step(step);
  }

  async step(step: Step): Promise<void> {
    if (step["error"] !== undefined) {
      const caught = await Promise.resolve().then(() => this.#perform(step)).then(() => undefined, (error: unknown) => error);
      assert.equal(eski.errorCode(caught), step["error"], `${JSON.stringify(step)} ${String(caught)}`);
      return;
    }
    let actual = plain(await this.#perform(step));
    if (step["save"] !== undefined) this.#saved.set(step["save"] as string, actual);
    if (step["expect"] === undefined) return;
    let expected = this.#resolve(step["expect"] as Json) as any;
    if (step["with"]?.order === "any") {
      if (Array.isArray(expected)) actual = [...(actual as string[])].sort();
      else {
        const sorted = (hits: any[]) => [...hits].sort((one, two) => (one.key < two.key ? -1 : 1));
        expected = { ...expected, hits: sorted(expected.hits) };
        actual = { ...(actual as any), hits: sorted((actual as any).hits) };
      }
    }
    assert.ok(matches(expected, actual), `${JSON.stringify(step)}\nexpected ${JSON.stringify(expected)}\nactual ${JSON.stringify(actual)}`);
  }

  async #perform(step: Step): Promise<unknown> {
    switch (step["do"]) {
      case "control": return control(step["request"]);
      case "sleep": return sleep(step["seconds"] * 1000);
      case "open": case "admin": {
        const client = (step["do"] === "open" ? eski.createEski(options(step)) : eski.createEskiAdmin(options(step) as eski.AdminOptions)) as Client;
        this.#opened.push(client);
        this.#clients.set(step["as"], client);
        await client.connect();
        return client.ping();
      }
      case "enter": return eski.runInScope(this.#resolve(step["scope"]), () => this.steps(step["steps"] ?? []));
    }
    const client = this.#clients.get(step["on"]) as Client;
    switch (step["do"]) {
      case "bind": this.#clients.set(step["as"], client.bind(this.#resolve(step["scope"])) as Client); return undefined;
      case "command": return client.sendCommand(step["args"]);
      case "pipeline": case "transaction": {
        const multi = client.multi();
        for (const command of step["commands"]) multi.addCommand(command);
        return (step["do"] === "pipeline" ? multi.execAsPipeline() : multi.exec()).catch((error: unknown) => {
          if (error instanceof MultiErrorReply) return error.replies;
          throw error;
        });
      }
      case "watch": return client.execute(async (leased) => {
        await leased.watch(step["keys"]);
        for (const command of step["during"]) await client.sendCommand(command);
        const multi = leased.multi();
        for (const command of step["commands"]) multi.addCommand(command);
        return multi.exec();
      });
      case "interleave": return Promise.all((step["scopes"] as eski.ScopeFields[]).map((scope) => eski.runInScope(scope, async () => {
        for (let turn = 0; turn < step["rounds"]; turn++) {
          const mark = `${scope.owner ?? ""}-${String(turn)}`;
          assert.equal(await client.set(`k:${String(turn)}`, mark), "OK");
          assert.equal(await client.get(`k:${String(turn)}`), mark);
          assert.deepEqual(await client.multi().get(`k:${String(turn)}`).dbSize().exec(), [mark, turn + 1 + Number(step["shared_keys"] ?? 0)]);
        }
      })));
    }
    return this.#call(client, step["api"], this.#resolve(step["with"]));
  }

  async #call(client: Client, api: string, { order: _order, ...given }: any): Promise<unknown> {
    const { index: name, text, field, vector, ...rest } = given;
    switch (api) {
      case "documents.put": return client.documents.put(given.key, given.value);
      case "documents.get": return client.documents.get(given.key);
      case "documents.delete": return client.documents.delete(given.key);
      case "vectors.add": return client.vectors.add(given.set, given.id, vector, { attributes: given.attributes });
      case "vectors.similar": return client.vectors.similar(given.set, vector, { count: given.count, filter: given.filter });
      case "vectors.remove": return client.vectors.remove(given.set, given.id);
      case "vectors.count": return client.vectors.count(given.set);
      case "contexts.create": return client.contexts.create();
      case "contexts.info": return client.contexts.info(given.handle);
      case "contexts.drop": return client.contexts.drop(given.handle);
      case "index.create": return client.index(name).create(given.prefix, given.fields);
      case "index.text": return client.index(name).text(text, rest);
      case "index.nearest": return client.index(name).nearest(field, vector, rest);
      case "index.hybrid": return client.index(name).hybrid(text, field, vector, rest);
      case "provenance": return client.provenance(given.key);
      case "whoami": return client.whoami();
      case "list_owners": {
        const owners: string[] = [];
        for await (const owner of client.listOwners()) owners.push(owner);
        return owners;
      }
      case "owner_info": return client.ownerInfo(given.owner);
      case "forget_owner": return client.forgetOwner(given.owner);
      case "set_owner_quota": return client.setOwnerQuota(given.owner, given.bytes);
    }
    throw new Error(`unknown call ${api}`);
  }
}

let runner = new Runner();
beforeEach(async () => { await control("reset"); runner = new Runner(); });
afterEach(async () => { await runner.close(); });
for (const { name, steps } of cases) test(name, { timeout: 30000 }, async () => { await runner.steps(steps); });
