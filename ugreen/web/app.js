"use strict";
const $ = (selector, root = document) => root.querySelector(selector);
const RECENT = "projectos.panels", SAVED = "projectos.projects";

const read = (key, fallback) => {
  try { return JSON.parse(localStorage.getItem(key)) ?? fallback; } catch { return fallback; }
};
const store = (key, value) => {
  try { localStorage.setItem(key, JSON.stringify(value)); } catch { /* private window: not remembered */ }
};

// While a panel shows search results, `found` holds them and `path` is empty, so no key can act on hidden files
const panes = [0, 1].map((side) => {
  const root = $(`.pane[data-side="${side}"]`);
  root.append($("#pane-template").content.cloneNode(true));
  return { side, root, path: "", items: [], cursor: 0, ticked: new Set(), sort: "name", down: false, found: null };
});
let active = panes[0];
let shares = [];

async function api(url, body) {
  const options = body === undefined ? {} : {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-ProjectOS": "1" },
    body: JSON.stringify(body),
  };
  const response = await fetch(url, options);
  const data = await response.json().catch(() => ({}));
  if (response.status === 401 && url !== "api/login") showSignIn();
  if (!response.ok) throw new Error(data.error || "The NAS did not answer.");
  return data;
}

const say = (text) => { $("#status").textContent = text; };
const join = (folder, name) => (folder ? `${folder}/${name}` : name);
const parent = (path) => path.split("/").slice(0, -1).join("/");
const ext = (item) => (item.dir || !item.name.includes(".") ? "" : item.name.split(".").pop().toLowerCase());
const remember = () => store(RECENT, panes.map((p) => (p.found ? p.found.back : p.path)));

function size(bytes) {
  const units = ["B", "KB", "MB", "GB", "TB"];
  let n = bytes, i = 0;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
  return `${i ? n.toFixed(1) : n} ${units[i]}`;
}

function sorted(pane) {
  const value = (item) => (pane.sort === "ext" ? ext(item) : pane.sort === "name" ? item.name.toLowerCase() : item[pane.sort]);
  // Size starts with the biggest and Date with the newest
  const flip = (pane.sort === "size" || pane.sort === "modified") !== pane.down ? -1 : 1;
  return [...pane.items].sort((a, b) => (b.dir - a.dir) || flip * (value(a) > value(b) ? 1 : value(a) < value(b) ? -1 : 0));
}

async function open(pane, path, focusName) {
  try {
    const data = await api(`api/list?path=${encodeURIComponent(path)}`);
    const same = pane.path === data.path && !pane.found;
    pane.found = null;
    pane.path = data.path;
    pane.items = data.items;
    if (!data.path) shares = data.items.map((i) => i.name);
    pane.ticked = new Set([...(same ? pane.ticked : [])].filter((n) => data.items.some((i) => i.name === n)));
    pane.cursor = same ? Math.min(pane.cursor, Math.max(data.items.length - 1, 0)) : 0;
    pane.free = data.free === undefined ? "" : `${size(data.free)} free of ${size(data.space)}`;
    if (focusName) pane.cursor = Math.max(sorted(pane).findIndex((i) => i.name === focusName), 0);
    draw(pane);
    remember();
    return true;
  } catch (error) {
    say(error.message);
    return false;
  }
}

function button(text, click) {
  const node = document.createElement("button");
  node.type = "button";
  node.textContent = text;
  node.addEventListener("click", click);
  return node;
}

// Show a folder in this panel and keep the keys working on it
function go(pane, path) {
  activate(pane);
  open(pane, path);
}

function up(pane) {
  if (pane.found) return open(pane, pane.found.back);
  return open(pane, parent(pane.path), pane.path.split("/").pop());
}

// The buttons on top: one per shared folder, then each folder of the path
function drawTop(pane) {
  const parts = pane.path.split("/");
  $(".drives", pane.root).replaceChildren(...shares.map((name) => {
    const drive = button(name, () => go(pane, name));
    if (parts[0] === name) drive.setAttribute("aria-current", "true");
    return drive;
  }));
  const crumbs = $(".path", pane.root);
  crumbs.title = pane.path;
  if (pane.found) crumbs.textContent = `Found for “${pane.found.query}”`;
  else if (!pane.path) crumbs.textContent = "Shared folders";
  else {
    crumbs.replaceChildren(...parts.flatMap((name, i) => {
      const crumb = button(name, () => go(pane, parts.slice(0, i + 1).join("/")));
      return i ? [" / ", crumb] : [crumb];
    }));
  }
  crumbs.scrollLeft = crumbs.scrollWidth;
}

function fileRow(pane, item, index) {
  const row = document.createElement("tr");
  row.className = [item.dir && "dir", pane.ticked.has(item.name) && "ticked", index === pane.cursor && "cursor"].filter(Boolean).join(" ");
  const cells = [
    (item.dir ? "📁 " : "📄 ") + item.name + (item.link ? " ↪" : ""),
    ext(item),
    item.dir ? "" : size(item.size),
    new Date(item.modified * 1000).toLocaleDateString(),
  ];
  cells.forEach((text, column) => {
    const cell = row.insertCell();
    cell.textContent = text;
    cell.title = text;
    if (column > 1) cell.className = "num";
  });
  row.addEventListener("click", (event) => {
    activate(pane);
    pane.cursor = index;
    if (event.metaKey || event.ctrlKey) tick(pane, item);
    draw(pane);
  });
  row.addEventListener("dblclick", () => openItem(pane, item));
  return row;
}

function foundRow(path) {
  const row = document.createElement("tr"), cell = row.insertCell();
  cell.colSpan = 4;
  cell.textContent = `📁 ${path}`;
  cell.title = path;
  row.addEventListener("click", () => go(panes[1], path));
  return row;
}

function draw(pane) {
  drawTop(pane);
  pane.root.classList.toggle("active", pane === active);
  const foot = $(".foot", pane.root);
  if (pane.found) {
    $("tbody", pane.root).replaceChildren(...pane.found.paths.map(foundRow));
    foot.textContent = `${pane.found.paths.length} folder(s) found`;
    return;
  }
  $("tbody", pane.root).replaceChildren(...sorted(pane).map((item, index) => fileRow(pane, item, index)));
  const ticked = pane.items.filter((i) => pane.ticked.has(i.name));
  const count = ticked.length ? `${ticked.length} ticked, ${size(ticked.reduce((sum, i) => sum + i.size, 0))} in files` : `${pane.items.length} items`;
  foot.textContent = [count, pane.free].filter(Boolean).join(" · ");
  $("tr.cursor", pane.root)?.scrollIntoView({ block: "nearest" });
}

function activate(pane) {
  if (active !== pane) { active = pane; panes.forEach(draw); }
  $("table", pane.root).focus({ preventScroll: true });
}

function tick(pane, item) {
  if (!pane.path) return;
  if (!pane.ticked.delete(item.name)) pane.ticked.add(item.name);
}

function openItem(pane, item) {
  if (item.dir) open(pane, join(pane.path, item.name));
  else download(join(pane.path, item.name));
}

function download(path) {
  const link = document.createElement("a");
  link.href = `api/download?path=${encodeURIComponent(path)}`;
  link.download = "";
  link.click();
}

const current = (pane) => sorted(pane)[pane.cursor];

// The ticked items, or the one under the cursor
function chosen() {
  if (!active.path) return [];
  if (active.ticked.size) return [...active.ticked];
  const item = current(active);
  return item ? [item.name] : [];
}

function question(text, { input, ok = "OK" } = {}) {
  const dialog = $("#ask"), field = $("#ask-input");
  $("#ask-text").textContent = text;
  $("#ask-ok").textContent = ok;
  field.hidden = input === undefined;
  field.value = input ?? "";
  dialog.returnValue = "";
  dialog.showModal();
  (field.hidden ? $("#ask-ok") : field).focus();
  return new Promise((resolve) => dialog.addEventListener("close", () => {
    resolve(dialog.returnValue === "ok" ? (field.hidden ? true : field.value.trim()) : null);
  }, { once: true }));
}

const listed = (names) => names.slice(0, 8).join("\n") + (names.length > 8 ? `\n... and ${names.length - 8} more` : "");

const refresh = () => Promise.all(panes.filter((p) => !p.found).map((p) => open(p, p.path)));

let busy = 0;

async function follow(job, title) {
  const bar = $("#progress");
  busy += 1;
  bar.hidden = false;
  try {
    for (;;) {
      const state = await api(`api/job?id=${job}`);
      if (state.state === "failed") return say(state.error);
      if (state.state === "done") {
        const { done, skipped, errors = [], zip } = state.result;
        say(zip ? `Made ${zip}` : `${title}: ${done} done, ${skipped} skipped${errors.length ? `, ${errors.length} failed` : ""}`);
        if (errors.length) await question(`Some items were left where they were:\n\n${listed(errors)}`);
        return;
      }
      bar.value = state.total ? state.done / state.total : 0;
      say(state.state === "waiting" ? `${title}: in line` : `${title}: ${Math.round(bar.value * 100)}%  ${state.name}`);
      await new Promise((resolve) => setTimeout(resolve, 300));
    }
  } finally {
    busy -= 1;
    bar.hidden = busy === 0;
    refresh();
  }
}

const actions = {
  async copy(move) {
    const from = active, to = panes[1 - active.side], names = chosen();
    if (!names.length) return say("Tick something first.");
    if (!to.path) return say("Open a folder on the other side first.");
    const verb = move ? "Move" : "Copy";
    if (!(await question(`${verb} ${names.length} item(s) to ${to.path}?\n\n${listed(names)}`, { ok: verb }))) return;
    const { job } = await api(move ? "api/move" : "api/copy", {
      sources: names.map((n) => join(from.path, n)), destination: to.path, newerOnly: $("#newer").checked,
    });
    from.ticked.clear();
    await follow(job, verb);
  },
  move() { return actions.copy(true); },
  async mkdir() {
    if (!active.path) return say("Open a shared folder first.");
    const name = await question("Name of the new folder", { input: "", ok: "Create" });
    if (!name) return;
    await api("api/mkdir", { path: active.path, name });
    await refresh();
  },
  async delete() {
    const pane = active, names = chosen();
    if (!names.length) return say("Tick something first.");
    const text = `Move ${names.length} item(s) to "ProjectOS Recycle"?\n\nFrom: ${pane.path}\n\n${listed(names)}`;
    if (!(await question(text, { ok: "Delete" }))) return;
    const { removed } = await api("api/delete", { paths: names.map((n) => join(pane.path, n)) });
    pane.ticked.clear();
    await refresh();
    say(`${removed} item(s) moved to "ProjectOS Recycle" at the top of the shared folder.`);
  },
  async zip() {
    const names = chosen(), to = panes[1 - active.side];
    if (!names.length) return say("Tick something first.");
    if (!to.path) return say("Open a folder on the other side first.");
    const { job } = await api("api/zip", { sources: names.map((n) => join(active.path, n)), destination: to.path });
    await follow(job, "Zip");
  },
  download() {
    const item = current(active);
    if (!item || item.dir) return say("Put the cursor on a file first.");
    download(join(active.path, item.name));
  },
  async save() {
    if (!active.path) return say("Open the folder you want to keep first.");
    const name = await question("Name for this project", { input: active.path.split("/").pop(), ok: "Save" });
    if (!name) return;
    store(SAVED, [...read(SAVED, []).filter((p) => p.path !== active.path), { name, path: active.path }]);
    drawProjects();
    say(`Saved ${name} to Projects on this browser.`);
  },
};

const run = (name) => Promise.resolve(actions[name]()).catch((error) => say(error.message));

function drawProjects() {
  const saved = read(SAVED, []).sort((a, b) => a.name.localeCompare(b.name));
  panes.forEach((pane) => {
    $(".projects", pane.root).replaceChildren(new Option("Projects", ""), ...saved.map((p) => new Option(p.name, p.path)));
  });
}

// Claude: it can open folders, tick and sort. It has no way to copy, move or delete.
let talk = [];

function line(role, text) {
  const node = document.createElement("p"), log = $("#chat-log");
  node.className = role;
  node.textContent = { user: "You: ", claude: "Claude: " }[role] ?? "";
  node.textContent += text;
  log.append(node);
  log.scrollTop = log.scrollHeight;
}

// * and ? as in a file search; everything else is taken as written
const wildcard = (pattern) => new RegExp(`^${[...pattern].map((c) =>
  (c === "*" ? ".*" : c === "?" ? "." : c.replace(/[.+^${}()|[\]\\]/, "\\$&"))).join("")}$`, "i");

async function act(step) {
  const pane = panes[step.side === "right" ? 1 : 0];
  if (step.action === "open") return open(pane, step.path);
  if (!pane.path) return false;
  if (step.action === "sort") {
    pane.sort = step.by === "date" ? "modified" : step.by;
    const biggestFirst = pane.sort === "size" || pane.sort === "modified";
    pane.down = biggestFirst ? step.order === "asc" : step.order === "desc";
  } else {
    const match = step.pattern ? wildcard(step.pattern) : null;
    const all = !step.names && !match;
    for (const { name } of pane.items) {
      if (!(all || step.names?.includes(name) || match?.test(name))) continue;
      if (step.action === "mark") pane.ticked.add(name);
      else pane.ticked.delete(name);
    }
  }
  draw(pane);
  return true;
}

$("#chat-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const box = $("#chat-box"), send = $("#chat-send"), text = box.value.trim();
  if (!text || send.disabled) return;
  const side = (pane) => ({ path: pane.path, ticked: [...pane.ticked] });
  const body = {
    question: text, model: $("#chat-model").value, share: $("#chat-share").checked,
    panels: { left: side(panes[0]), right: side(panes[1]) }, history: talk.slice(-24),
  };
  line("user", text);
  box.value = "";
  send.disabled = true;
  send.textContent = "Thinking...";
  try {
    const answer = await api("api/ask", body);
    talk = [...talk, { role: "user", text }, { role: "claude", text: answer.reply }];
    line("claude", answer.reply);
    for (const step of answer.actions) await act(step);
  } catch (error) {
    line("note", error.message);
  } finally {
    send.disabled = false;
    send.textContent = "Send";
  }
});

panes.forEach((pane) => {
  const table = $("table", pane.root);
  table.setAttribute("aria-label", pane.side ? "Right files" : "Left files");
  table.addEventListener("focus", () => activate(pane));
  $(".up", pane.root).addEventListener("click", () => { activate(pane); up(pane); });
  $(".projects", pane.root).addEventListener("change", (event) => {
    activate(pane);
    if (event.target.value) open(pane, event.target.value);
    event.target.value = "";
  });
  pane.root.querySelectorAll("th").forEach((head) => head.addEventListener("click", () => {
    pane.down = pane.sort === head.dataset.sort && !pane.down;
    pane.sort = head.dataset.sort;
    draw(pane);
  }));
});

$("#actions").addEventListener("click", (event) => {
  const name = event.target.dataset.do;
  if (name) run(name);
});

const FKEYS = { F3: "download", F5: "copy", F6: "move", F7: "mkdir", F8: "delete", F9: "zip" };

document.addEventListener("keydown", (event) => {
  if ($("#app").hidden || $("#ask").open) return;
  if ((event.metaKey || event.ctrlKey) && event.key === "f") { event.preventDefault(); return $("#query").focus(); }
  if (FKEYS[event.key]) { event.preventDefault(); return run(FKEYS[event.key]); }
  if (event.key === "F2") { event.preventDefault(); return refresh(); }
  if (["INPUT", "SELECT", "BUTTON"].includes(event.target.tagName) || event.metaKey || event.ctrlKey) return;
  const pane = active, item = current(pane), last = pane.items.length - 1;
  const step = { ArrowDown: 1, ArrowUp: -1, PageDown: 15, PageUp: -15, Home: -Infinity, End: Infinity }[event.key];
  if (step !== undefined) pane.cursor = Math.max(0, Math.min(last, pane.cursor + step));
  else if (event.key === " " && item) { tick(pane, item); pane.cursor = Math.min(last, pane.cursor + 1); }
  else if (event.key === "Enter" && item) openItem(pane, item);
  else if (event.key === "Backspace") up(pane);
  else if (event.key === "Delete") run("delete");
  else if (event.key === "Tab") activate(panes[1 - pane.side]);
  else return;
  event.preventDefault();
  draw(pane);
});

const closeSearch = () => panes[0].found && open(panes[0], panes[0].found.back);

$("#find").addEventListener("submit", async (event) => {
  event.preventDefault();
  const query = $("#query").value.trim();
  if (!query) return closeSearch();
  const pane = panes[0];
  say("Searching...");
  try {
    const { found } = await api(`api/find?q=${encodeURIComponent(query)}`);
    pane.found = { query, paths: found, back: pane.found ? pane.found.back : pane.path };
    pane.path = "";
    pane.items = [];
    pane.cursor = 0;
    pane.ticked.clear();
    activate(pane);
    draw(pane);
    say(found.length ? `${found.length} folder(s) found. Click one to open it on the right.` : "No folder with that name.");
  } catch (error) {
    say(error.message);
  }
});
$("#query").addEventListener("search", () => { if (!$("#query").value) closeSearch(); });

function showSignIn() {
  $("#app").hidden = true;
  $("#signin").hidden = false;
  $("#password").focus();
}

async function start() {
  try { shares = (await api("api/list?path=")).items.map((i) => i.name); } catch { return showSignIn(); }
  $("#signin").hidden = true;
  $("#app").hidden = false;
  const last = read(RECENT, ["", ""]);
  for (const pane of panes) {
    if (!(await open(pane, last[pane.side] || ""))) await open(pane, "");
  }
  drawProjects();
  say("");
  activate(panes[0]);
  $("#chat").hidden = !(await api("api/claude")).available;
}

$("#signin").addEventListener("submit", async (event) => {
  event.preventDefault();
  try {
    await api("api/login", { password: $("#password").value });
    $("#password").value = "";
    $("#signin-error").textContent = "";
    await start();
  } catch (error) {
    $("#signin-error").textContent = error.message;
  }
});

start();
