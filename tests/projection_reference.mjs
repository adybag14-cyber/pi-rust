// Deterministic, independently written fixture generator for Pi v3 projection.
// Compare the retained record order and message mapping separately: a label,
// hidden row or replaced message does not necessarily emit a message.
// See packages/coding-agent/src/core/session-manager.ts at b008d46c1c1fd04c06ba26689613cc7a0b1c58ca.
// No imports, provider, shell, archive reads or execution of upstream code.
let seed = 0x912e0c43;
function choose(n) {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  return Math.floor((seed / 2 ** 32) * n);
}

function expected(rows, selected) {
  const byId = new Map(rows.map((r) => [r.id, r]));
  let cursor = selected === null ? rows.at(-1) : byId.get(selected);
  const path = [];
  while (cursor) {
    path.unshift(cursor);
    cursor = byId.get(cursor.parentId);
  }
  let thinking = "off", model = null, provider = null;
  for (const row of path) {
    if (row.type === "thinking_level_change") thinking = row.thinkingLevel;
    if (row.type === "model_change") {
      model = row.modelId;
      provider = row.provider;
    } else if (row.message?.role === "assistant") {
      model = row.message.model;
      provider = row.message.provider;
    }
  }
  const last = path.findLastIndex((r) => r.type === "compaction");
  let context = path;
  if (last >= 0) {
    const keep = path.findIndex((r) => r.id === path[last].firstKeptEntryId);
    if (keep < 0 || keep > last) throw new Error("bad checkpoint");
    const before = path.slice(keep, last).filter((r) => r.message?.role !== "system");
    context = [path[last], ...before, ...path.slice(last + 1)];
  }
  const edits = new Map(context.filter((r) => r.type === "context_edit").map((r) => [r.targetId, r]));
  const messages = [];
  const entries = context.map((row, i) => {
    const edit = edits.get(row.id);
    let value = null;
    if (edit?.replacement !== null) {
      switch (row.type) {
        case "compaction":
          if (i === 0) value = "[Compaction summary]\n" + row.summary;
          break;
        case "branch_summary":
          if (row.summary) value = "[Branch summary]\n" + row.summary;
          break;
        case "custom_message":
          value = edit?.replacement.content ?? row.content ?? "";
          break;
        case "message":
          if (row.message.role !== "system") value = edit?.replacement.content ?? row.message.content ?? "";
          break;
      }
    }
    const index = value === null ? null : messages.push({ id: row.id, value }) - 1;
    return { id: row.id, kind: row.type, source_index: rows.indexOf(row), edit_id: edit?.id ?? null, message_index: index };
  });
  return { selected, leaf: path.at(-1)?.id ?? null, thinking, model, provider, entries, messages };
}

for (let n = 0; n < 96; n++) {
  const rows = [];
  let parentId = null;
  function add(type, fields) {
    const id = "n" + (rows.length + 1);
    rows.push({ id, parentId, type, ...fields });
    parentId = id;
    return id;
  }
  function user(content) { return add("message", { message: { role: "user", content } }); }
  function edit(targetId, content) {
    return add("context_edit", { targetId, replacement: content === null ? null : { content } });
  }
  const question = user("untouched:" + n);
  add("model_change", { provider: "fixture", modelId: "old-" + n });
  const split = add("thinking_level_change", { thinkingLevel: choose(2) ? "high" : "off" });
  const side = edit(question, "other branch");
  add("message", { message: { role: "system", content: "never provider instructions" } });
  const other = add("message", { message: { role: "assistant", provider: "side", model: "alternate", content: "answer" } });
  parentId = split;
  const a = user([undefined, null, "", "e\u0301", "multi\nline"][choose(5)]);
  const old = add("compaction", { summary: "earlier", firstKeptEntryId: choose(2) ? question : a });
  const b = add("message", { message: { role: "assistant", provider: "local", model: "mock", content: "response" } });
  add("custom", { data: "private state" });
  const note = add("custom_message", { customType: "note", content: "annotation", display: false });
  const summary = add("branch_summary", { summary: choose(2) ? "branch" : "" });
  add("message", { message: { role: "system", content: "ignored" } });
  edit(a, "earlier revision");
  const keep = [question, split, a, old, b, note, summary][choose(7)];
  const checkpoint = add("compaction", { summary: "checkpoint", firstKeptEntryId: keep });
  edit(choose(2) ? b : note, "replacement " + choose(17));
  edit(a, choose(2) ? "final" : null);
  edit(choose(2) ? checkpoint : summary, null);
  const selected = [side, other, old, b, note, summary, checkpoint];
  const header = { type: "session", id: "fixture-" + n, cwd: "/nowhere", version: 3 };
  const source = [header, ...rows].map((r) => JSON.stringify(r)).join(n % 2 ? "\n" : "\r\n\r\n");
  const probes = [null, other, old, selected[choose(selected.length)]].map((id) => expected(rows, id));
  process.stdout.write(JSON.stringify({ source, probes }) + "\n");
}
