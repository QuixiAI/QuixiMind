"use strict";
const invoke = window.__TAURI__.core.invoke;
const memory = (action, input = {}) => invoke("memory", { action, input });
const $ = (id) => document.getElementById(id);
const paths = {
  plus: "M5 12h14M12 5v14",
  down: "m6 9 6 6 6-6",
  up: "M12 19V5m-7 7 7-7 7 7",
  x: "M6 6l12 12M6 18 18 6",
  rail: "M4 4h16q2 0 2 2v12q0 2-2 2H4q-2 0-2-2V6q0-2 2-2M9 4v16",
  search: "M18 10a7.5 7.5 0 1 0-15 0 7.5 7.5 0 1 0 15 0M16 16l5 5",
  books: "M3 4v16M7 4v16M11 6v14M15 4l6 15",
  brain:
    "M12 6a4 4 0 0 0-8 1 5 5 0 0 0 0 9 4 4 0 0 0 8 2V6a4 4 0 0 1 8 1 5 5 0 0 1 0 9 4 4 0 0 1-8 2M8 10q4 0 4 4m0 1q0-5 4-5M4 7l2 1m14-1-2 1M4 16l2-1m14 1-2-1",
  pin: "m14 3 7 7-2 2-2-1-5 6v3l-8-8h3l6-5-1-2 2-2ZM8 16l-5 5",
  upload: "M12 16V3m-5 5 5-5 5 5M4 14v5q0 2 2 2h12q2 0 2-2v-5",
  activity: "M2 12h5l3-8 4 16 3-8h5",
  layers: "m12 3 10 5-10 5L2 8l10-5ZM2 12l10 5 10-5M2 16l10 5 10-5",
  file: "M5 3h9l5 5v13H5zM14 3v6h5M8 13h8m-8 4h6",
  history: "M3 11a9 9 0 1 1 2 7M3 5v6h6m3-4v6l3 2",
  lock: "M5 10h14v11H5zM8 10V7a4 4 0 1 1 8 0v3M12 15v2",
  settings: "M4 7h10m4 0h2M4 17h2m4 0h10M18 7a2 2 0 1 1-4 0 2 2 0 1 1 4 0M10 17a2 2 0 1 1-4 0 2 2 0 1 1 4 0",
  trash: "M3 6h18m-12 0V3h6v3M5 6l1 15h12l1-15M10 10v7m4-7v7",
  chat: "M21 14q0 4-4 4H9l-6 3V7q0-4 4-4h10q4 0 4 4z",
  check: "m4 12 5 5L20 6",
};
function icon(name) {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  for (const [k, v] of Object.entries({
    viewBox: "0 0 24 24",
    fill: "none",
    stroke: "currentColor",
    "stroke-width": "1.75",
    "stroke-linecap": "round",
    "stroke-linejoin": "round",
    "aria-hidden": "true",
  }))
    svg.setAttribute(k, v);
  const p = document.createElementNS(svg.namespaceURI, "path");
  p.setAttribute("d", paths[name]);
  svg.append(p);
  return svg;
}
document.querySelectorAll("[data-i]").forEach((el) => el.prepend(icon(el.dataset.i)));
for (let i = 0; i < 29; i++) {
  const ellipse = document.createElementNS("http://www.w3.org/2000/svg", "ellipse");
  ellipse.setAttribute("rx", "47");
  ellipse.setAttribute("ry", String(20 + 4 * Math.sin(i * 0.42)));
  ellipse.setAttribute("transform", `rotate(${i * 6.2}) translate(${5 * Math.sin(i * 0.3)} 0)`);
  $("orb").append(ellipse);
}
function el(tag, cls = "", text = "") {
  const n = document.createElement(tag);
  n.className = cls;
  n.textContent = text;
  return n;
}
function btn(label, action, cls = "", symbol) {
  const n = el("button", cls, label);
  if (symbol) n.prepend(icon(symbol));
  n.onclick = action;
  return n;
}
const div = (cls, text) => el("div", cls, text),
  p = (t) => el("p", "", t),
  h = (t) => el("h3", "", t);
let current = null,
  home = { chats: [], docs: [], profile: { items: [] }, stats: {} },
  thread = [],
  evidence = null,
  busy = false,
  drawer = "",
  toastTimer;
let provider = "Memory",
  model = "Memory search",
  models = {},
  manual = false,
  endpoint = "";
const names = [
  "Memory",
  "Ollama",
  "LM Studio",
  "llama.cpp",
  "vLLM",
  "QuixiGate",
  "OpenAI",
  "OpenRouter",
  "Custom",
];
const modal = $("modal"),
  body = $("body"),
  details = $("details"),
  prompt = $("prompt"),
  feed = $("transcript");
const uid = () =>
  crypto.randomUUID?.() ||
  "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, (c) => {
    const n = crypto.getRandomValues(new Uint8Array(1))[0] & 15;
    return (c === "x" ? n : (n & 3) | 8).toString(16);
  });
function toast(t, delay = 4500) {
  clearTimeout(toastTimer);
  $("notice").textContent = t;
  $("notice").hidden = false;
  toastTimer = setTimeout(() => ($("notice").hidden = true), delay);
}
function dialog(title, ...nodes) {
  $("heading").textContent = title;
  body.replaceChildren(...nodes);
  if (!modal.open) modal.showModal();
}
function error(e) {
  const message = String(e?.message || e);
  if (modal.open) {
    body.querySelector(".error")?.remove();
    body.append(div("error danger", message));
  } else toast(message, 8000);
}
window.addEventListener("unhandledrejection", (e) => error(e.reason));
$("close").onclick = () => modal.close();
modal.addEventListener("click", (e) => {
  if (e.target === modal) {
    const r = modal.getBoundingClientRect();
    if (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom) modal.close();
  }
});
function pick(name, id) {
  provider = name;
  model = id;
  $("modelName").textContent = name === "Memory" ? id : `${name} · ${id}`;
  $("model").title = `${name} / ${id}`;
  privacy();
}
function privacy() {
  const caption = $("privacy");
  const info =
    provider === "Apple" ? " · On-device chat" : provider === "Memory" ? "" : ` · Context sent to ${provider}`;
  caption.replaceChildren(
    icon("lock"),
    (home.engine === "postgres" ? "Chats saved to PostgreSQL" : "Chats saved in local memory") + info,
  );
}
function providers() {
  const select = el("select"),
    key = el("input"),
    url = el("input"),
    id = el("input"),
    list = el("select"),
    form = div(""),
    info = p(""),
    note = p("");
  list.id = "modelList";
  id.placeholder = "Type a model ID";
  list.onchange = () => {
    id.hidden = !!list.value;
    id.value = list.value;
    if (!list.value) id.focus();
  };
  key.type = "password";
  key.placeholder = "Optional · kept in memory for this session";
  key.autocomplete = "off";
  url.placeholder = "https://example.com/v1";
  url.value = endpoint;
  for (const n of names) select.add(new Option(n + (models[n]?.length ? " · detected" : ""), n));
  select.value = provider;
  function field(label, input) {
    const n = el("label", "", label);
    n.append(input);
    return n;
  }
  const load = btn("Load models", async () => {
    load.disabled = true;
    load.textContent = "Connecting…";
    const n = select.value,
      base = url.value;
    try {
      const items = await invoke("configure", { provider: n, base: url.value, key: key.value, list: true });
      if (select.value !== n || base !== url.value) return;
      models[n] = items;
      fill();
      note.textContent = items.length
        ? `${items.length} models available`
        : "No chat models found. Enter an ID manually.";
    } catch (e) {
      note.textContent = String(e);
    } finally {
      load.disabled = false;
      load.textContent = "Load models";
    }
  });
  const save = btn(
    "Use model",
    async () => {
      const n = select.value;
      if (n !== "Memory" && n !== "Apple") {
        if (!id.value.trim()) {
          id.focus();
          note.textContent = "Choose or type a model first.";
          return;
        }
        if (n === "Custom") endpoint = url.value;
        await invoke("configure", { provider: n, base: url.value, key: key.value, list: false });
      }
      manual = true;
      pick(n, n === "Apple" ? "On-device" : n === "Memory" ? "Memory search" : id.value.trim());
      modal.close();
    },
    "primary",
  );
  function fill() {
    const items = models[select.value] || [];
    list.replaceChildren(...items.map((m) => new Option(m, m)), new Option("Custom model…", ""));
    id.value = select.value === provider ? model : (items[0] ?? "");
    list.value = items.includes(id.value) ? id.value : "";
    list.hidden = !items.length;
    id.hidden = !!list.value;
  }
  function update() {
    const n = select.value;
    key.value = "";
    note.textContent = "";
    fill();
    if (n === provider) id.value = model;
    info.textContent =
      n === "Apple"
        ? "Use Apple Intelligence on this Mac. No API key required."
        : n === "Memory"
          ? "Search your memory and quote matching passages. Works offline without a generative model."
          : "Your message, recent turns and matching evidence go to this provider. Choose a server you trust.";
    form.replaceChildren();
    if (n !== "Memory" && n !== "Apple") {
      if (n === "Custom") form.append(field("OpenAI-compatible base URL", url));
      const modelField = field("Model", list);
      modelField.append(id);
      form.append(field("API key", key), modelField, note);
    }
    load.hidden = n === "Memory" || n === "Apple";
  }
  select.onchange = update;
  url.oninput = () => {
    key.value = "";
    id.value = "";
    list.replaceChildren();
    list.hidden = true;
    id.hidden = false;
  };
  const row = div("row");
  row.append(load, save);
  update();
  dialog("Provider & model", field("Provider", select), info, form, row);
}
$("model").onclick = $("settings").onclick = providers;
function sidebar() {
  $("history").replaceChildren();
  if (!home.chats.length) $("history").append(div("quiet", "Your chats will appear here."));
  for (const c of home.chats) {
    const b = btn("", () => openChat(c.id), c.id === current ? "current" : "", "chat");
    b.append(el("span", "clip", c.title));
    b.title = c.title;
    $("history").append(b);
  }
  $("title").textContent = home.chats.find((c) => c.id === current)?.title ?? "New chat";
  $("docCount").textContent = home.docs.length;
  $("pinCount").textContent = home.profile.items.length;
  $("engine").textContent =
    home.embedding === "starting"
      ? "Starting embeddings…"
      : home.engine === "postgres"
        ? "PostgreSQL connected"
        : "Local memory active";
  document.querySelector(".dot").classList.toggle("waiting", home.embedding === "starting");
  privacy();
}
let refreshTimer;
async function refresh() {
  clearTimeout(refreshTimer);
  home = await memory("home");
  sidebar();
  if (drawer) panel(drawer);
  if (home.embedding === "starting") refreshTimer = setTimeout(refresh, 2400);
}
function closePanel() {
  drawer = "";
  $("drawer").hidden = true;
}
$("dismiss").onclick = closePanel;
function panel(name) {
  drawer = name;
  $("drawer").hidden = false;
  details.replaceChildren();
  $("panelTitle").textContent = name;
  const stat = (n, t) => {
    const b = div("card");
    b.append(el("strong", "", n), t);
    return b;
  };
  if (name === "Library") {
    details.append(btn("Ingest files", ingest, "primary", "upload"), h("Documents & images"));
    if (!home.docs.length)
      details.append(
        p("Import files to ask questions across your library."),
        btn("Try a sample doc", sample, "card", "file"),
      );
    for (const doc of home.docs) {
      const b = btn("", () => viewDoc(doc.id), "card", "file");
      const desc = div("clip", doc.uri.split("/").pop());
      desc.append(
        div("meta", `${doc.chunks} chunks · ${doc.trust === "verified_doc" ? "Chat enabled" : "Library only"}`),
      );
      b.append(desc);
      details.append(b);
    }
  } else if (name === "Core memory") {
    details.append(p("Pin a message or begin it with “Remember” to keep a preference across chats."));
    for (const m of home.profile.items) {
      const item = div("card", m.content);
      item.append(
        btn(
          "Unpin",
          async () => {
            await memory("unpin", { id: m.memory_id });
            await refresh();
            if (current) await openChat(current);
          },
          "inline",
          "pin",
        ),
      );
      details.append(item);
    }
    if (!home.profile.items.length)
      details.append(
        btn(
          "Save a preference",
          () => {
            closePanel();
            suggest("Remember that I prefer short answers.");
          },
          "card",
          "plus",
        ),
      );
    if (home.profile.excluded)
      details.append(p(`${home.profile.excluded} more entries exceed the profile budget.`));
  } else {
    const stats = div("stats");
    stats.append(
      stat(home.chats.length, "Chats"),
      stat(home.docs.length, "Documents"),
      stat(home.profile.items.length, "Core memories"),
      stat(
        home.docs.reduce((n, d) => d.chunks + n, 0),
        "File chunks",
      ),
    );
    details.append(
      stats,
      h("Retrieval"),
      p(
        home.embedding === "starting"
          ? "Preparing the embedding model. Keyword search is ready."
          : home.embedding === "off"
            ? "Keyword search"
            : `Hybrid search · ${home.embedding}`,
      ),
    );
    if (evidence) {
      details.append(
        h("Last turn"),
        p(`${evidence.refs.length} matching excerpts · ${evidence.hybrid ? "Hybrid" : "Keyword"} retrieval`),
      );
      for (const [i, ref] of evidence.refs.entries()) {
        const item = div("card");
        item.append(div("meta", `[${i + 1}] ${ref.label}`), p(ref.text));
        details.append(item);
      }
    } else details.append(p("Send a message to see the passages used in the response."));
    details.append(
      h("Storage"),
      p(
        `${home.engine === "postgres" ? "PostgreSQL" : "PGlite · on this device"} · ${home.stats.pending || 0} pending reviews · ${home.stats.quarantined || 0} quarantined`,
      ),
    );
    if (current && !busy)
      details.append(btn("Forget chat", () => forget("session", current), "danger", "trash"));
  }
}
function toggle(name) {
  if (drawer === name) closePanel();
  else panel(name);
}
$("inspect").onclick = $("status").onclick = () => toggle("Memory");
$("pins").onclick = () => toggle("Core memory");
$("library").onclick = () => toggle("Library");
$("collapse").onclick = () => document.body.classList.toggle("fold");
async function forget(kind, id) {
  const a = { kind, id };
  const preview = await memory("forget", a);
  const go = btn(
    "Forget permanently",
    async () => {
      await memory("forget", { ...a, confirm: preview.fingerprint });
      modal.close();
      if (kind === "session") await openChat(null);
      evidence = null;
      await refresh();
    },
    "primary",
  );
  dialog(
    "Forget this " + (kind === "session" ? "chat" : "file") + "?",
    p(
      `This permanently erases ${preview.count} records and their linked evidence. The same origin will be blocked from future import. This cannot be undone.`,
    ),
    go,
  );
}
async function viewDoc(id, line) {
  const doc = await memory("document", { id });
  if (!doc) {
    toast("Document is no longer available.");
    return;
  }
  const prose = div("prose", doc.content);
  const row = div("row");
  row.append(
    btn(
      "Ask about this file",
      () => {
        modal.close();
        closePanel();
        suggest(`What does ${doc.uri.split("/").pop()} say about `);
      },
      "",
      "chat",
    ),
    btn("Forget", () => forget("source", id), "danger", "trash"),
  );
  dialog(doc.uri.split("/").pop(), row, prose);
  if (line) {
    const lines = doc.content.split("\n");
    const mark = el("mark", "", lines[line - 1] ?? "");
    prose.replaceChildren(
      lines.slice(0, line - 1).join("\n") + "\n",
      mark,
      "\n" + lines.slice(line).join("\n"),
    );
    mark.scrollIntoView({ block: "center" });
  }
}
function suggest(t) {
  prompt.value = t;
  resize();
  prompt.focus();
}
async function sample() {
  if (busy) return;
  await memory("sample");
  await refresh();
  panel("Library");
  suggest("When and where does Project Orchard launch?");
}
$("sample").onclick = sample;
$("remember").onclick = () => suggest("Remember that I prefer concise answers with examples.");
$("recall").onclick = () => suggest("What did we discuss about ");
function ingest() {
  if (busy) return;
  const check = el("input");
  check.type = "checkbox";
  check.checked = true;
  const label = el("label", "", "Use these files in chat");
  label.prepend(check);
  const button = btn(
    "Choose files",
    async () => {
      button.disabled = true;
      button.textContent = "Importing…";
      try {
        const results = await invoke("ingest", { trust: check.checked });
        if (!results.length) {
          modal.close();
          return;
        }
        await refresh();
        panel("Library");
        const failed = results.filter((x) => x.error);
        if (failed.length)
          dialog("Import results", ...results.map((x) => p(`${x.name} · ${x.error || "Imported"}`)));
        else {
          modal.close();
          toast(`${results.length} file(s) ready in your library`);
          prompt.focus();
        }
      } finally {
        button.disabled = false;
        button.textContent = "Choose files";
      }
    },
    "primary",
    "upload",
  );
  dialog(
    "Ingest documents",
    p(
      "Select one or more PDFs, Word documents, notes, text files, source files or images. Original files stay in place.",
    ),
    label,
    p("Only enable files you trust. Matching passages can be sent to your selected chat provider."),
    button,
  );
}
$("ingest").onclick = ingest;
function search() {
  const q = el("input");
  q.placeholder = "Find words in any chat…";
  q.maxLength = 512;
  const container = div("");
  let timer;
  function draw(ids) {
    const results = home.chats.filter((c) => !ids || ids.has(c.id));
    container.replaceChildren(
      ...results.map((c) =>
        btn(
          c.title,
          () => {
            modal.close();
            openChat(c.id);
          },
          "card",
          "chat",
        ),
      ),
    );
    if (!results.length) container.append(p("No matching chats."));
  }
  q.oninput = () => {
    clearTimeout(timer);
    const text = q.value.trim();
    timer = setTimeout(async () => {
      const matches = text ? await memory("search", { text }) : null;
      if (q.value.trim() === text) draw(matches && new Set(matches.map((m) => m.id)));
    }, 160);
  };
  draw();
  dialog("Search chats", q, container);
  q.focus();
}
$("search").onclick = search;
function draw() {
  $("flow").classList.toggle("empty", !thread.length && !busy);
  feed.replaceChildren();
  for (const msg of thread) {
    const user = msg.role === "user",
      row = div("message " + msg.role);
    if (user) {
      const pin = btn(
        msg.pinned ? "In core memory" : "Pin to memory",
        async () => {
          if (!msg.pinned) {
            await memory("pin", { id: msg.id });
            await refresh();
            msg.pinned = true;
            draw();
          }
          panel("Core memory");
        },
        "inline",
        msg.pinned ? "check" : "pin",
      );
      row.append(div("prose bubble", msg.text));
      if (msg.id) row.append(pin);
    } else {
      const answer = div("answer"),
        by = div("");
      by.append(el("strong", "", "QuixiMind"), el("small", "", "  ·  " + (msg.model || "Memory search")));
      const content = div("prose");
      // Format only text nodes. Never render HTML from the model or a document.
      for (const [i, part] of msg.text.split("\x60\x60\x60").entries()) {
        if (i % 2) content.append(el("pre", "", part.trim()));
        else
          for (const [j, span] of part.split("**").entries())
            content.append(j % 2 ? el("strong", "", span) : span);
      }
      answer.append(by, content);
      const citations = div("citations");
      for (const [i, r] of (msg.citations || []).entries()) {
        const b = btn(
          "",
          async () => {
            if (r.source) await viewDoc(r.source, r.line);
            else if (r.chat && r.chat !== current) await openChat(r.chat);
            else if (r.chat) {
              panel("Memory");
            } else panel(r.label === "Core memory" ? "Core memory" : "Memory");
          },
          "",
          r.chat ? "chat" : r.source ? "file" : "brain",
        );
        b.append(el("span", "clip", `${i + 1} · ${r.label}${r.line ? " · L" + r.line : ""}`));
        citations.append(b);
      }
      answer.append(citations);
      row.append(div("logo"), answer);
    }
    feed.append(row);
  }
  if (busy) {
    const wait = div("message", "Recalling memory…");
    wait.id = "busy";
    feed.append(wait);
  }
  feed.scrollTop = feed.scrollHeight;
}
let navigation = 0;
async function openChat(id) {
  if (busy) return;
  const nav = ++navigation;
  const items = id ? await memory("thread", { id }) : [];
  if (nav !== navigation || busy) return;
  current = id;
  thread = items;
  evidence = null;
  sidebar();
  draw();
  suggest("");
  if (drawer) panel(drawer);
}
$("new").onclick = () => openChat(null);
function resize() {
  prompt.style.height = "auto";
  prompt.style.height = prompt.scrollHeight + "px";
  $("send").disabled = !prompt.value.trim() || busy;
}
prompt.oninput = resize;
prompt.onkeydown = (e) => {
  if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    if (!busy) prompt.form.requestSubmit();
  }
};
document.addEventListener("keydown", (e) => {
  if (modal.open) return;
  if (e.key === "Escape") closePanel();
  if (!e.metaKey && !e.ctrlKey) return;
  const key = e.key.toLowerCase();
  if (key === "n" || key === "k") {
    e.preventDefault();
    if (key === "n") openChat(null);
    else search();
  }
});
prompt.form.onsubmit = async (e) => {
  e.preventDefault();
  const text = prompt.value.trim();
  if (!text || busy) return;
  current ??= "ui-" + uid();
  busy = true;
  evidence = null;
  navigation++;
  const args = { id: current, message: uid(), reply: uid(), text, provider, model };
  thread.push({ role: "user", text });
  draw();
  suggest("");
  $("model").disabled = $("ingest").disabled = $("settings").disabled = true;
  try {
    evidence = await invoke("ask", args);
  } catch (err) {
    error(err);
  } finally {
    busy = false;
    resize();
    $("model").disabled = $("ingest").disabled = $("settings").disabled = false;
    try {
      thread = await memory("thread", { id: args.id });
      if (!thread.length || thread.at(-1).role === "user") {
        if (!prompt.value) suggest(text);
      }
      await refresh();
    } finally {
      draw();
    }
  }
};
if (!navigator.platform.includes("Mac"))
  document.querySelectorAll("kbd").forEach((k) => (k.textContent = k.textContent.replace("⌘", "Ctrl")));
async function startup() {
  try {
    await refresh();
  } catch (e) {
    $("engine").textContent = "Memory unavailable";
    dialog(
      "Could not open memory",
      p(String(e)),
      btn(
        "Retry",
        () => {
          modal.close();
          startup();
        },
        "primary",
      ),
    );
    return;
  }
  const found = await invoke("discover");
  models = { ...found, ...models };
  if (found.Apple) names.splice(1, 0, "Apple");
  if (!manual && !busy && !thread.length && !modal.open && !prompt.value) {
    const local = names.slice(1, names.indexOf("QuixiGate")).find((n) => found[n]?.length);
    if (local) pick(local, found[local][0]);
  }
}
startup();
