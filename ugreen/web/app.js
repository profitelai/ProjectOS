"use strict";
const $ = (selector, root = document) => root.querySelector(selector);
const RECENT = "projectos.panels", SAVED = "projectos.projects";

const read = (key, fallback) => {
  try { return JSON.parse(localStorage.getItem(key)) ?? fallback; } catch { return fallback; }
};
const store = (key, value) => {
  try { localStorage.setItem(key, JSON.stringify(value)); } catch { /* private window: not remembered */ }
};

const panes = [0, 1].map((side) => {
  const root = $(`.pane[data-side="${side}"]`);
  root.append($("#pane-template").content.cloneNode(true));
  return { side, root, path: "", items: [], cursor: 0, ticked: new Set(), sort: "name", down: false };
});
let active = panes[0];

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
    const same = pane.path === data.path;
    pane.path = data.path;
    pane.items = data.items;
    pane.ticked = new Set([...(same ? pane.ticked : [])].filter((n) => data.items.some((i) => i.name === n)));
    pane.cursor = same ? Math.min(pane.cursor, Math.max(data.items.length - 1, 0)) : 0;
    pane.free = data.free === undefined ? "" : `${size(data.free)} free of ${size(data.space)}`;
    if (focusName) pane.cursor = Math.max(sorted(pane).findIndex((i) => i.name === focusName), 0);
    draw(pane);
    store(RECENT, panes.map((p) => p.path));
    return true;
  } catch (error) {
    say(error.message);
    return false;
  }
}

function draw(pane) {
  $(".path", pane.root).textContent = pane.path || "Shared folders";
  pane.root.classList.toggle("active", pane === active);
  const rows = sorted(pane).map((item, index) => {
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
  });
  $("tbody", pane.root).replaceChildren(...rows);
  const ticked = pane.items.filter((i) => pane.ticked.has(i.name));
  const count = ticked.length ? `${ticked.length} ticked, ${size(ticked.reduce((sum, i) => sum + i.size, 0))} in files` : `${pane.items.length} items`;
  $(".foot", pane.root).textContent = [count, pane.free].filter(Boolean).join(" · ");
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

const refresh = () => Promise.all(panes.map((p) => open(p, p.path)));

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

panes.forEach((pane) => {
  const table = $("table", pane.root);
  table.setAttribute("aria-label", pane.side ? "Right files" : "Left files");
  table.addEventListener("focus", () => activate(pane));
  $(".up", pane.root).addEventListener("click", () => { activate(pane); open(pane, parent(pane.path), pane.path.split("/").pop()); });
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
  else if (event.key === "Backspace") open(pane, parent(pane.path), pane.path.split("/").pop());
  else if (event.key === "Delete") run("delete");
  else if (event.key === "Tab") activate(panes[1 - pane.side]);
  else return;
  event.preventDefault();
  draw(pane);
});

$("#find").addEventListener("submit", async (event) => {
  event.preventDefault();
  const query = $("#query").value.trim();
  if (!query) return refresh();
  const pane = panes[0];
  say("Searching...");
  try {
    const { found } = await api(`api/find?q=${encodeURIComponent(query)}`);
    activate(pane);
    say(found.length ? `${found.length} folder(s) found. Click one to open it on the right.` : "No folder with that name.");
    const rows = found.map((path) => {
      const row = document.createElement("tr"), cell = row.insertCell();
      cell.colSpan = 4;
      cell.textContent = `📁 ${path}`;
      cell.title = path;
      row.addEventListener("click", () => { open(panes[1], path); activate(panes[1]); });
      return row;
    });
    $("tbody", pane.root).replaceChildren(...rows);
    $(".path", pane.root).textContent = `Found for "${query}"`;
  } catch (error) {
    say(error.message);
  }
});
$("#query").addEventListener("search", () => { if (!$("#query").value) refresh(); });

function showSignIn() {
  $("#app").hidden = true;
  $("#signin").hidden = false;
  $("#password").focus();
}

async function start() {
  try { await api("api/list?path="); } catch { return showSignIn(); }
  $("#signin").hidden = true;
  $("#app").hidden = false;
  const last = read(RECENT, ["", ""]);
  for (const pane of panes) {
    if (!(await open(pane, last[pane.side] || ""))) await open(pane, "");
  }
  drawProjects();
  say("");
  activate(panes[0]);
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
