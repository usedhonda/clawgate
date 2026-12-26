// A question that was answered in the terminal leaves no event behind, so the
// Gateway only learns about it from later completions. On 2026-03-13 such a
// leftover question held back every completion of a project for seven hours.
import { mock, test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// The handlers are private to gateway.js. Expose them to this test only.
const hooks = registerHooks({
  load(url, context, nextLoad) {
    const loaded = nextLoad(url, context);
    if (!url.includes("/src/gateway.js?expiry")) return loaded;
    return { ...loaded, source: `${loaded.source}\nexport { handleTmuxQuestion, handleTmuxCompletion, getInteractionPending, pendingQuestions };` };
  },
});
const gateway = await import("../gateway.js?expiry");
process.env.CLAWGATE_INTERACTION_PENDING_STRICT_V2 = "0";
const lenient = await import("../gateway.js?expiry-lenient");
delete process.env.CLAWGATE_INTERACTION_PENDING_STRICT_V2;
hooks.deregister();

const MINUTE = 60_000;
const contexts = [];
const logs = [];
for (const instance of [gateway, lenient]) {
  instance.setGatewayRuntime({
    config: { current: () => ({}) },
    channel: { reply: { dispatchReplyWithBufferedBlockDispatcher: async ({ ctx }) => { contexts.push(ctx); } } },
  });
}
mock.timers.enable({ apis: ["Date"], now: Date.UTC(2026, 0, 1) });

let id = 0;
const common = {
  accountId: "default", apiUrl: "http://127.0.0.1:9", cfg: {}, sendTmuxMessage: async () => ({ ok: true }),
  log: { info: (line) => logs.push(line) },
};

async function ask(project, options = "Yes\nNo", instance = gateway) {
  await instance.handleTmuxQuestion({ ...common, event: { id: ++id, payload: {
    project, mode: "autonomous", question_text: "Deploy now?", question_id: "q1",
    question_options: options, question_selected: "1",
  } } });
}

async function complete(project, extra = {}, instance = gateway) {
  contexts.length = 0;
  await instance.handleTmuxCompletion({ ...common, event: { id: ++id, payload: {
    project, mode: "autonomous", text: `Finished step ${id} without asking anything.`, ...extra,
  } } });
  assert.equal(contexts.length, 1, "each completion reaches the reviewer once");
  return contexts[0]._clawgateSource;
}

test("a recent question still marks the next completion as waiting", async () => {
  await ask("recent");
  mock.timers.tick(10 * MINUTE);
  assert.equal(await complete("recent"), "tmux_interaction_pending");
  assert.match(contexts[0].Body, /Deploy now\?/);
  assert.match(contexts[0].Body, / 1\. Yes\n>>> 2\. No/);
  assert.equal(gateway.getInteractionPending("recent").reason, "pending_question");
  assert.equal(gateway.pendingQuestions.get("recent").questionId, "q1", "the question keeps its id");
});

test("a leftover question expires after ten quiet minutes", async () => {
  await ask("quiet");
  mock.timers.tick(10 * MINUTE + 1);
  assert.equal(await complete("quiet"), "tmux_completion");
  assert.equal(gateway.getInteractionPending("quiet"), null);
  assert.ok(logs.some((line) => line.endsWith("stale_pending_cleared project=quiet age_ms=600001")));
  mock.timers.tick(1);
  assert.equal(await complete("quiet"), "tmux_completion", "it does not come back");
  assert.equal(logs.filter((line) => line.includes("stale_pending_cleared project=quiet")).length, 1, "it is reported once");
});

test("frequent completions do not keep a leftover question alive", async () => {
  await ask("busy");
  const seen = [];
  for (let minute = 4; minute <= 20; minute += 4) {
    mock.timers.tick(4 * MINUTE);
    seen.push(await complete("busy"));
  }
  assert.deepEqual(seen, [
    "tmux_interaction_pending", "tmux_interaction_pending",
    "tmux_completion", "tmux_completion", "tmux_completion",
  ]);
});

test("a prompt that is still on screen renews the question", async () => {
  await ask("open");
  for (let minute = 6; minute <= 24; minute += 6) {
    mock.timers.tick(6 * MINUTE);
    assert.equal(await complete("open", { waiting_reason: "permission_prompt" }), "tmux_interaction_pending");
  }
  mock.timers.tick(6 * MINUTE);
  assert.equal(await complete("open"), "tmux_interaction_pending", "seen six minutes ago");
  mock.timers.tick(6 * MINUTE);
  assert.equal(await complete("open"), "tmux_completion", "not seen for twelve minutes");
});

test("choices printed in the terminal are evidence of their own", async () => {
  const text = "Which branch?\n● main\n❯ release";
  assert.equal(await complete("printed", { text }), "tmux_interaction_pending");
  assert.match(contexts[0].Body, /Which branch\?/);
  assert.match(contexts[0].Body, / 1\. main\n>>> 2\. release/);
  assert.equal(gateway.getInteractionPending("printed").reason, "option_markers");
});

test("printed choices replace and renew an old question", async () => {
  await ask("reprinted");
  mock.timers.tick(11 * MINUTE);
  const text = "Which branch?\n❯ main\n○ release";
  assert.equal(await complete("reprinted", { text }), "tmux_interaction_pending");
  assert.match(contexts[0].Body, /Which branch\?/);
  assert.match(contexts[0].Body, />>> 1\. main\n +2\. release/);
  assert.doesNotMatch(contexts[0].Body, /Deploy now/);
  mock.timers.tick(9 * MINUTE);
  assert.equal(await complete("reprinted"), "tmux_interaction_pending", "seen nine minutes ago");
});

test("a permission prompt keeps the details of an old question", async () => {
  await ask("permission");
  mock.timers.tick(11 * MINUTE);
  assert.equal(await complete("permission", { waiting_reason: "permission_prompt" }), "tmux_interaction_pending");
  assert.equal(gateway.getInteractionPending("permission").reason, "permission_prompt");
  assert.match(contexts[0].Body, /Deploy now\?/);
});

test("a question without a real choice does not hold back completions", async () => {
  await ask("single", "Continue");
  assert.equal(await complete("single"), "tmux_completion");
  assert.equal(await complete("footer", { text: "Working tree is clean\n? for shortcuts" }), "tmux_completion");
});

test("the lenient setting accepts a footer but expires questions the same way", async () => {
  assert.equal(await complete("plain", {}, lenient), "tmux_completion");
  const text = "Working tree is clean\n? for shortcuts";
  assert.equal(await complete("footer", { text }, lenient), "tmux_interaction_pending");
  assert.equal(lenient.getInteractionPending("footer").reason, "shortcuts_footer");
  await ask("busy", "Yes\nNo", lenient);
  const seen = [];
  for (let minute = 4; minute <= 12; minute += 4) {
    mock.timers.tick(4 * MINUTE);
    seen.push(await complete("busy", {}, lenient));
  }
  assert.deepEqual(seen, ["tmux_interaction_pending", "tmux_interaction_pending", "tmux_completion"]);
});
