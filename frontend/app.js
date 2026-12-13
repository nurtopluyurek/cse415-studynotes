// StudyNotes front end. Without a config.js (local preview) it runs in demo mode with sample data.
const cfg = window.STUDYNOTES_CONFIG;
const DEMO = !cfg;
const $ = (id) => document.getElementById(id);
let allNotes = [];

// ---------- Google Analytics 4 ----------
window.dataLayer = window.dataLayer || [];
function gtag() { dataLayer.push(arguments); }
if (cfg?.gaMeasurementId) {
  const s = document.createElement("script");
  s.async = true;
  s.src = `https://www.googletagmanager.com/gtag/js?id=${cfg.gaMeasurementId}`;
  document.head.appendChild(s);
  gtag("js", new Date());
  gtag("config", cfg.gaMeasurementId);
}

// ---------- Microsoft Entra ID (MSAL) ----------
const msalApp = DEMO ? null : new window.msal.PublicClientApplication({
  auth: {
    clientId: cfg.spaClientId,
    authority: `https://login.microsoftonline.com/${cfg.tenantId}`,
    redirectUri: window.location.origin,
  },
  cache: { cacheLocation: "sessionStorage" },
});
const loginRequest = { scopes: [cfg?.apiScope] };

async function getToken() {
  const account = msalApp.getActiveAccount();
  try {
    return (await msalApp.acquireTokenSilent({ ...loginRequest, account })).accessToken;
  } catch {
    return (await msalApp.acquireTokenPopup(loginRequest)).accessToken;
  }
}

async function api(path, options = {}) {
  if (DEMO) return demoApi(path, options);
  const token = await getToken();
  const res = await fetch(`${cfg.apiBaseUrl}${path}`, {
    ...options,
    headers: { ...(options.headers || {}), Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(body.error || `HTTP ${res.status}`);
  return body;
}

// PUT the file to the presigned S3 URL with progress reporting.
function uploadToStorage(url, file, contentType, onProgress) {
  if (DEMO) {
    return new Promise((resolve) => {
      let p = 0;
      const t = setInterval(() => { p += 20; onProgress(p); if (p >= 100) { clearInterval(t); resolve(); } }, 120);
    });
  }
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open("PUT", url);
    xhr.setRequestHeader("Content-Type", contentType);
    xhr.upload.onprogress = (e) => e.lengthComputable && onProgress(Math.round((e.loaded / e.total) * 100));
    xhr.onload = () => (xhr.status < 300 ? resolve() : reject(new Error(`upload failed (HTTP ${xhr.status})`)));
    xhr.onerror = () => reject(new Error("upload failed (network)"));
    xhr.send(file);
  });
}

// ---------- Helpers ----------
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

function fileKind(name = "") {
  const ext = name.split(".").pop().toLowerCase();
  if (ext === "pdf") return ["pdf", "PDF"];
  if (["png", "jpg", "jpeg"].includes(ext)) return ["img", "IMG"];
  if (ext === "md") return ["md", "MD"];
  return ["txt", "TXT"];
}

function formatSize(bytes) {
  if (!bytes) return "0 KB";
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

function timeAgo(iso) {
  const s = (Date.now() - new Date(iso)) / 1000;
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.floor(s / 60)} min ago`;
  if (s < 86400) return `${Math.floor(s / 3600)} h ago`;
  return new Date(iso).toLocaleDateString();
}

function toast(message, type = "") {
  const el = document.createElement("div");
  el.className = `toast ${type}`;
  el.textContent = message;
  $("toasts").appendChild(el);
  setTimeout(() => { el.classList.add("leaving"); setTimeout(() => el.remove(), 250); }, 3800);
}

// ---------- Rendering ----------
function showSignedIn(name) {
  $("userName").textContent = name;
  $("avatar").textContent = name.split(/\s+/).map((w) => w[0]).slice(0, 2).join("").toUpperCase();
  $("greeting").textContent = `Welcome back, ${name.split(/\s+/)[0]} 👋`;
  $("userChip").hidden = false;
  $("signOut").hidden = false;
  $("welcome").hidden = true;
  $("app").hidden = false;
  gtag("set", "user_properties", { signed_in: "yes" });
  loadNotes();
}

function renderStats() {
  const courses = new Set(allNotes.map((n) => n.course).filter((c) => c && c !== "-"));
  $("statTotal").textContent = allNotes.length;
  $("statCourses").textContent = courses.size;
  $("statSize").textContent = formatSize(allNotes.reduce((sum, n) => sum + (n.sizeBytes || 0), 0));

  const options = [...courses].sort();
  const filter = $("courseFilter");
  const current = filter.value;
  filter.innerHTML = `<option value="">All courses</option>` + options.map((c) => `<option>${esc(c)}</option>`).join("");
  filter.value = options.includes(current) ? current : "";
  $("courseList").innerHTML = options.map((c) => `<option value="${esc(c)}">`).join("");
}

function renderNotes() {
  const q = $("search").value.trim().toLowerCase();
  const course = $("courseFilter").value;
  const notes = allNotes.filter((n) =>
    (!course || n.course === course) &&
    (!q || `${n.title} ${n.course} ${n.fileName}`.toLowerCase().includes(q)));

  if (!notes.length) {
    $("notes").innerHTML = allNotes.length
      ? `<li class="empty"><span class="big">🔍</span><b>No matching notes</b><span>Try another search or course.</span></li>`
      : `<li class="empty"><span class="big">📝</span><b>No notes yet</b><span>Upload your first note using the form.</span></li>`;
    return;
  }

  $("notes").innerHTML = notes.map((n) => {
    const [kind, label] = fileKind(n.fileName);
    const uploaded = n.status === "UPLOADED";
    return `<li class="note">
      <span class="file-icon ${kind}">${label}</span>
      <div class="note-main">
        <span class="note-title" title="${esc(n.title)}">${esc(n.title)}</span>
        <span class="note-meta">
          ${n.course && n.course !== "-" ? `<span class="tag">${esc(n.course)}</span>` : ""}
          <span>${esc(n.fileName)}</span>
          ${n.sizeBytes ? `<span>${formatSize(n.sizeBytes)}</span>` : ""}
          <span>${timeAgo(n.createdAt)}</span>
        </span>
      </div>
      <span class="badge ${uploaded ? "ok" : "warn"}">${uploaded ? "Uploaded" : "Processing"}</span>
      ${uploaded
        ? `<button class="btn btn-ghost btn-sm" data-id="${esc(n.id)}">Open</button>`
        : `<span></span>`}
    </li>`;
  }).join("");
}

async function loadNotes({ quiet = false } = {}) {
  const btn = $("refresh");
  btn.classList.add("spin");
  if (!quiet && !allNotes.length) $("notes").innerHTML = `<li class="skeleton"></li><li class="skeleton"></li><li class="skeleton"></li>`;
  try {
    ({ notes: allNotes } = await api("/notes"));
    renderStats();
    renderNotes();
  } catch (err) {
    $("notes").innerHTML = `<li class="empty"><span class="big">⚠️</span><b>Could not load notes</b><span>${esc(err.message)}</span></li>`;
  } finally {
    btn.classList.remove("spin");
  }
}

// ---------- Events ----------
$("notes").addEventListener("click", async (e) => {
  const id = e.target.closest("[data-id]")?.dataset.id;
  if (!id) return;
  // Open the tab synchronously inside the click, otherwise popup blockers drop it after the await.
  const tab = window.open("about:blank", "_blank");
  try {
    const { url } = await api(`/notes/${id}/download`);
    gtag("event", "open_note");
    if (tab) {
      tab.opener = null;
      tab.location.href = url;
    } else {
      window.location.href = url;
    }
  } catch (err) {
    tab?.close();
    toast(`Could not open note: ${err.message}`, "error");
  }
});

const dropZone = $("dropZone");
const fileInput = document.querySelector('#uploadForm input[name="file"]');
function updateDropText() {
  const file = fileInput.files[0];
  dropZone.classList.toggle("has-file", !!file);
  $("dropText").innerHTML = file ? `${esc(file.name)} · ${formatSize(file.size)}` : "Drag a file here or <u>browse</u>";
}
fileInput.addEventListener("change", updateDropText);
["dragenter", "dragover"].forEach((ev) => dropZone.addEventListener(ev, () => dropZone.classList.add("drag")));
["dragleave", "drop"].forEach((ev) => dropZone.addEventListener(ev, () => dropZone.classList.remove("drag")));

$("uploadForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const form = e.target;
  const file = fileInput.files[0];
  const button = form.querySelector('button[type="submit"]');
  const bar = $("progress");
  const contentType = file.type || (file.name.endsWith(".md") ? "text/markdown" : "text/plain");
  if (file.size > 10 * 1024 * 1024) return toast("File is larger than 10 MB", "error");

  button.disabled = true;
  button.textContent = "Uploading…";
  bar.hidden = false;
  bar.firstElementChild.style.width = "0%";
  try {
    const { uploadUrl } = await api("/notes", {
      method: "POST",
      body: JSON.stringify({
        title: form.title.value, course: form.course.value,
        fileName: file.name, contentType, size: file.size,
      }),
    });
    await uploadToStorage(uploadUrl, file, contentType, (p) => { bar.firstElementChild.style.width = `${p}%`; });

    // GA4 custom event
    gtag("event", "upload_note", {
      course: form.course.value || "-",
      file_type: contentType,
      file_size_kb: Math.round(file.size / 1024),
    });

    toast("Note uploaded – AWS Lambda is processing it", "success");
    form.reset();
    updateDropText();
    await loadNotes({ quiet: true });
    setTimeout(() => loadNotes({ quiet: true }), 3000);
    setTimeout(() => loadNotes({ quiet: true }), 8000);
  } catch (err) {
    toast(`Upload failed: ${err.message}`, "error");
  } finally {
    button.disabled = false;
    button.textContent = "Upload note";
    setTimeout(() => { bar.hidden = true; }, 600);
  }
});

$("search").addEventListener("input", renderNotes);
$("courseFilter").addEventListener("change", renderNotes);
$("refresh").addEventListener("click", () => loadNotes({ quiet: true }));
$("signIn").addEventListener("click", () => (DEMO ? showSignedIn("Demo Student") : msalApp.loginRedirect(loginRequest)));
$("signOut").addEventListener("click", () => (DEMO ? location.reload() : msalApp.logoutRedirect()));

if (!DEMO) {
  msalApp.initialize().then(async () => {
    const result = await msalApp.handleRedirectPromise();
    if (result?.account) gtag("event", "login", { method: "entra_id" });
    const account = result?.account ?? msalApp.getAllAccounts()[0];
    if (account) {
      msalApp.setActiveAccount(account);
      showSignedIn(account.name || account.username);
    }
  });
}

// ---------- Demo mode (local preview only) ----------
function demoApi(path, options) {
  const now = Date.now();
  if (!window.__demoNotes) {
    window.__demoNotes = [
      { id: "1", title: "Week 5 – Serverless functions", course: "CSE 415", fileName: "week5-serverless.pdf", status: "UPLOADED", sizeBytes: 842000, createdAt: new Date(now - 2 * 3600e3).toISOString() },
      { id: "2", title: "Terraform cheatsheet", course: "CSE 415", fileName: "terraform.md", status: "UPLOADED", sizeBytes: 12400, createdAt: new Date(now - 26 * 3600e3).toISOString() },
      { id: "3", title: "Graph algorithms summary", course: "CSE 321", fileName: "graphs.pdf", status: "UPLOADED", sizeBytes: 1320000, createdAt: new Date(now - 72 * 3600e3).toISOString() },
      { id: "4", title: "Whiteboard – architecture", course: "CSE 415", fileName: "architecture.png", status: "PENDING", sizeBytes: null, createdAt: new Date(now - 40e3).toISOString() },
    ];
  }
  const notes = window.__demoNotes;
  if (path === "/notes" && options.method === "POST") {
    const b = JSON.parse(options.body);
    const note = { id: String(now), title: b.title, course: b.course || "-", fileName: b.fileName, status: "PENDING", sizeBytes: null, createdAt: new Date().toISOString() };
    notes.unshift(note);
    setTimeout(() => Object.assign(note, { status: "UPLOADED", sizeBytes: b.size }), 2500);
    return Promise.resolve({ id: note.id, uploadUrl: "demo" });
  }
  if (path.endsWith("/download")) return Promise.resolve({ url: "about:blank" });
  return new Promise((r) => setTimeout(() => r({ user: "Demo Student", notes: [...notes] }), 400));
}
