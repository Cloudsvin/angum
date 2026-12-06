(function () {
  "use strict";

  const CFG = window.CLOUD_SITE || {};
  const VFS = window.CLOUD_VFS || {};
  const NODES = window.CLOUD_NODES || [];

  // Shared Audit Log persisted in sessionStorage across pages
  const AUDIT_KEY = "cloud_audit_stream_v1";
  const defaultAudit = [
    { time: "18:41:02", node: "edge-eu-01", event: "ZFS_SCRUB_VERIFIED", src: "internal://" + (CFG.poolName || "nvme-raidz2"), status: "CLEAN (0 ERR)" },
    { time: "18:42:19", node: CFG.gwHost || "gw-01", event: "TLS13_HANDSHAKE", src: "185.220.101.42 (ECDHE-ECDSA)", status: "VERIFIED" },
    { time: "18:44:05", node: "node-05.worm", event: "IMMUTABLE_SNAPSHOT", src: "zfs://pub@snap-20261128-1844", status: "LOCKED" },
    { time: "18:45:30", node: CFG.gwHost || "gw-01", event: "AUTOINDEX_PUB_READ", src: "GET /pub/SHA256SUMS.txt", status: "200 OK" }
  ];

  function loadAuditLogs() {
    try {
      const raw = sessionStorage.getItem(AUDIT_KEY);
      if (raw) {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed) && parsed.length) return parsed;
      }
    } catch (_) {}
    return defaultAudit.slice();
  }

  let auditLogs = loadAuditLogs();

  function addAuditLogEntry(event, src, status) {
    const now = new Date().toISOString().slice(11, 19);
    auditLogs.unshift({ time: now, node: CFG.gwHost || "gw-01", event, src, status });
    if (auditLogs.length > 14) auditLogs.pop();
    try { sessionStorage.setItem(AUDIT_KEY, JSON.stringify(auditLogs)); } catch (_) {}
    renderAuditLogs();
  }

  function renderAuditLogs() {
    const tbody = document.getElementById("audit-log-body");
    if (!tbody) return;
    tbody.innerHTML = auditLogs.map((l) => {
      const isErr = /DENIED|401|403|FAIL/.test(l.status);
      return `<tr>
        <td class="mono muted">${esc(l.time)}</td>
        <td class="mono accent-soft">${esc(l.node)}</td>
        <td class="mono" style="font-weight:600;">${esc(l.event)}</td>
        <td class="mono muted">${esc(l.src)}</td>
        <td style="text-align:right;"><span class="pill-tag ${isErr ? "pill-err" : "pill-ok"}">${esc(l.status)}</span></td>
      </tr>`;
    }).join("");
  }

  function esc(s) {
    return String(s == null ? "" : s)
      .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function formatBytes(bytes) {
    if (!bytes) return "—";
    const k = 1024;
    const units = ["B", "KB", "MB", "GB"];
    const i = Math.floor(Math.log(bytes) / Math.log(k));
    return parseFloat((bytes / Math.pow(k, i)).toFixed(2)) + " " + units[i];
  }

  // Toast notifications
  window.showToast = function (message, type) {
    const container = document.getElementById("toast-container");
    if (!container) return;
    const el = document.createElement("div");
    el.className = "toast-item" + (type === "error" ? " err" : "");
    el.innerHTML = `<span class="pulse-dot" style="flex-shrink:0;"></span><span>${esc(message)}</span>`;
    container.appendChild(el);
    requestAnimationFrame(() => el.classList.add("show"));
    setTimeout(() => {
      el.classList.remove("show");
      setTimeout(() => el.remove(), 280);
    }, 3600);
  };

  window.copyText = function (text, successMsg) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(
        () => window.showToast(successMsg || "Copied to clipboard", "success"),
        () => fallbackCopy(text, successMsg)
      );
    } else {
      fallbackCopy(text, successMsg);
    }
  };

  function fallbackCopy(text, successMsg) {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    try {
      document.execCommand("copy");
      window.showToast(successMsg || "Copied to clipboard", "success");
    } catch (_) {
      window.showToast("Clipboard copy failed", "error");
    }
    ta.remove();
  }

  window.copyWebDavUrl = function () {
    window.copyText(`https://${CFG.gwHost}/dav/`, "WebDAV endpoint copied to clipboard");
  };
  window.copyCliCommand = function () {
    window.copyText(`curl -I https://${CFG.gwHost}/pub/`, "cURL command copied to clipboard");
  };

  // Login Modal
  let activeAuthTab = "pass";
  window.openLoginModal = function () {
    const m = document.getElementById("login-modal");
    const errBox = document.getElementById("modal-error-box");
    if (errBox) errBox.classList.add("hidden");
    if (!m) return;
    m.classList.remove("hidden");
    requestAnimationFrame(() => m.classList.add("open"));
  };
  window.closeLoginModal = function () {
    const m = document.getElementById("login-modal");
    if (!m) return;
    m.classList.remove("open");
    setTimeout(() => m.classList.add("hidden"), 200);
  };
  window.setAuthTab = function (tab) {
    activeAuthTab = tab;
    const errBox = document.getElementById("modal-error-box");
    if (errBox) errBox.classList.add("hidden");
    ["pass", "token", "sso"].forEach((t) => {
      const b = document.getElementById("tab-" + t);
      if (b) b.classList.toggle("active", t === tab);
    });
    const show = (id, cond) => {
      const el = document.getElementById(id);
      if (el) el.classList.toggle("hidden", !cond);
    };
    show("field-user-group", tab === "pass");
    show("field-pass-group", tab === "pass");
    show("field-token-group", tab === "token");
    show("field-sso-group", tab === "sso");
  };

  function failAuthentication(btnId, errBoxId, passInputId, cardId, userVal) {
    const btn = document.getElementById(btnId);
    const errBox = document.getElementById(errBoxId);
    const passIn = document.getElementById(passInputId);
    const card = document.getElementById(cardId);
    if (!btn) return;
    const orig = btn.innerHTML;
    btn.disabled = true;
    btn.style.opacity = "0.75";
    btn.innerHTML = `<svg class="ic spin" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5"><circle cx="12" cy="12" r="9" opacity="0.28"/><path d="M12 3a9 9 0 0 1 9 9"/></svg><span>Verifying key in KMS Vault...</span>`;

    setTimeout(() => {
      btn.disabled = false;
      btn.style.opacity = "";
      btn.innerHTML = orig;
      if (errBox) errBox.classList.remove("hidden");
      if (passIn) {
        passIn.value = "";
        passIn.classList.add("input-err");
        passIn.focus();
      }
      if (card) {
        card.classList.remove("shake");
        void card.offsetWidth;
        card.classList.add("shake");
      }
      addAuditLogEntry("IAM_AUTH_REJECTED", `User: ${userVal || "unknown"} (PAM/LDAP)`, "401 DENIED");
      window.showToast(`Access rejected by ${CFG.brand} SecOps node`, "error");
    }, 700);
  }

  window.handleQuickLogin = function (e) {
    e.preventDefault();
    const u = document.getElementById("quick-username")?.value || "admin";
    failAuthentication("quick-login-btn", "quick-error-box", "quick-password", "quick-login-card", u);
  };
  window.handleModalSubmit = function (e) {
    e.preventDefault();
    const u = document.getElementById("modal-user")?.value || "sso-user";
    const passId = activeAuthTab === "token" ? "modal-token" : "modal-pass";
    failAuthentication("modal-submit-btn", "modal-error-box", passId, "modal-card", u);
  };

  // Virtual File System (/pub/) & File Inspector Modal
  let currentFsPath = "/pub";
  const urlParams = new URLSearchParams(window.location.search);
  const initDir = urlParams.get("dir");
  if (initDir && VFS[initDir]) currentFsPath = initDir;

  function findVirtualFile(dirPath, fileName) {
    const d = VFS[dirPath];
    return d ? d.children.find((c) => c.name === fileName) : null;
  }

  window.setFsPath = function (p) {
    if (VFS[p]) {
      currentFsPath = p;
      renderVirtualFS();
    }
  };

  window.renderVirtualFS = function () {
    const tree = document.getElementById("fs-tree-nav");
    const crumbs = document.getElementById("fs-breadcrumbs");
    const tbody = document.getElementById("fs-table-body");
    const statusEl = document.getElementById("fs-status-count");
    if (!tree || !tbody) return;

    const query = (document.getElementById("fs-search")?.value || "").toLowerCase().trim();
    const sortMode = document.getElementById("fs-sort")?.value || "name";

    tree.innerHTML = Object.keys(VFS).map((p) => {
      const act = p === currentFsPath;
      const lbl = p === "/pub" ? "/pub (Root)" : "└─ " + p.replace("/pub/", "");
      return `<button type="button" class="tree-btn ${act ? "active" : ""}" onclick="setFsPath('${esc(p)}')">
        <span class="truncate">${esc(lbl)}</span>
        <span class="subtle" style="font-size:10px;">${VFS[p].children.length}</span>
      </button>`;
    }).join("");

    const parts = currentFsPath.split("/").filter(Boolean);
    let built = "";
    crumbs.innerHTML = parts.map((part) => {
      built += "/" + part;
      const tgt = built;
      return `<button type="button" class="btn-sm accent-soft mono" style="padding:3px 7px;" onclick="setFsPath('${esc(tgt)}')">${esc(part)}</button><span class="subtle">/</span>`;
    }).join("");

    let items = [...(VFS[currentFsPath]?.children || [])];
    if (query) {
      items = [];
      Object.keys(VFS).forEach((k) => {
        VFS[k].children.forEach((it) => {
          if (it.name.toLowerCase().includes(query) || (it.sha256 && it.sha256.includes(query))) {
            items.push({ ...it, parentDir: k });
          }
        });
      });
    }

    items.sort((a, b) => {
      if (a.type === "dir" && b.type !== "dir") return -1;
      if (a.type !== "dir" && b.type === "dir") return 1;
      if (sortMode === "size") return b.size - a.size;
      if (sortMode === "date") return b.date.localeCompare(a.date);
      return a.name.localeCompare(b.name);
    });

    let html = "";
    if (currentFsPath !== "/pub" && !query) {
      const parent = currentFsPath.substring(0, currentFsPath.lastIndexOf("/")) || "/pub";
      html += `<tr class="row-click" onclick="setFsPath('${esc(parent)}')">
        <td class="mono accent-soft" style="font-weight:600;">.. (Parent directory)</td>
        <td class="mono subtle hide-sm">drwxr-xr-x</td>
        <td class="mono muted">—</td>
        <td class="mono muted hide-sm">—</td>
        <td class="mono subtle" style="text-align:right;">UP</td>
      </tr>`;
    }

    items.forEach((it) => {
      if (it.type === "dir") {
        html += `<tr class="row-click" onclick="setFsPath('${esc(it.path)}')">
          <td class="mono accent-soft" style="font-weight:700;">📁 ${esc(it.name)}/</td>
          <td class="mono subtle hide-sm">${esc(it.perms)}</td>
          <td class="mono muted">DIR</td>
          <td class="mono muted hide-sm">${esc(it.date)}</td>
          <td style="text-align:right;"><span class="btn btn-dark btn-sm mono">Open</span></td>
        </tr>`;
      } else {
        const ctxDir = it.parentDir || currentFsPath;
        const glyph = it.type === "svg-media" ? "🖼" : it.type === "binary" ? "📦" : "📄";
        html += `<tr>
          <td class="mono row-click" onclick="inspectVirtualFile('${esc(ctxDir)}','${esc(it.name)}')">
            <div style="font-weight:600;">${glyph} ${esc(it.name)}</div>
            <div class="fs-sha">SHA256: ${esc((it.sha256 || "").slice(0, 16))}...</div>
          </td>
          <td class="mono subtle hide-sm">${esc(it.perms)}</td>
          <td class="mono accent-soft">${formatBytes(it.size)}</td>
          <td class="mono muted hide-sm">${esc(it.date)}</td>
          <td style="text-align:right;white-space:nowrap;">
            <button type="button" class="btn btn-dark btn-sm mono" onclick="inspectVirtualFile('${esc(ctxDir)}','${esc(it.name)}')">Inspect</button>
            <button type="button" class="btn btn-gold btn-sm mono" onclick="downloadVirtualFile('${esc(ctxDir)}','${esc(it.name)}')" title="Download">↓</button>
          </td>
        </tr>`;
      }
    });

    tbody.innerHTML = html || `<tr><td colspan="5" class="mono subtle" style="text-align:center;padding:30px;">No objects match your filter</td></tr>`;
    if (statusEl) statusEl.textContent = `Current path: ${currentFsPath}/ • Objects: ${items.length}`;
  };

  window.inspectVirtualFile = function (dirPath, fileName) {
    const file = findVirtualFile(dirPath, fileName);
    const modal = document.getElementById("file-preview-modal");
    if (!file || !modal) return;

    document.getElementById("preview-title").textContent = `${dirPath}/${file.name}`;
    document.getElementById("preview-meta").textContent = `Size: ${formatBytes(file.size)} • Modified: ${file.date} • Mode: ${file.perms}`;
    document.getElementById("preview-checksum").textContent = `SHA256: ${file.sha256}`;

    const body = document.getElementById("preview-body");
    if (file.type === "svg-media") {
      const svgUrl = (CFG.svgPaths || {})[file.mediaKey] || "";
      body.innerHTML = `<div style="border-radius:12px;overflow:hidden;border:1px solid rgba(var(--accent-rgb),0.22);background:var(--bg-950);padding:8px;"><img src="${esc(svgUrl)}" alt="${esc(file.name)}" style="width:100%;height:auto;"></div>`;
    } else {
      body.innerHTML = `<pre class="code-pre" style="max-height:none;white-space:pre-wrap;">${esc(file.content || "")}</pre>`;
    }

    const dlBtn = document.getElementById("preview-download-btn");
    if (dlBtn) dlBtn.onclick = () => window.downloadVirtualFile(dirPath, fileName);

    modal.classList.remove("hidden");
    requestAnimationFrame(() => modal.classList.add("open"));
  };

  window.openMediaPreview = function (mediaKey) {
    const slug = CFG.slug || "angum";
    const mapName = {
      rack: `${slug}-rack-42u-blueprint.svg`,
      crypto: "kms-envelope-encryption-spec.svg",
      mesh: "geo-raft-replication-topology.svg"
    };
    window.inspectVirtualFile("/pub/media", mapName[mediaKey]);
  };

  window.closeFilePreview = function () {
    const modal = document.getElementById("file-preview-modal");
    if (!modal) return;
    modal.classList.remove("open");
    setTimeout(() => modal.classList.add("hidden"), 200);
  };

  window.downloadVirtualFile = function (dirPath, fileName) {
    const file = findVirtualFile(dirPath, fileName);
    if (!file) return;
    if (file.type === "svg-media") {
      const svgUrl = (CFG.svgPaths || {})[file.mediaKey] || "";
      const a = document.createElement("a");
      a.href = svgUrl;
      a.download = file.name;
      document.body.appendChild(a);
      a.click();
      a.remove();
    } else {
      const mime = file.name.endsWith(".json") ? "application/json" : "text/plain;charset=utf-8";
      const blob = new Blob([file.content || ""], { type: mime });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = file.name;
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(url);
    }
    addAuditLogEntry("READ_PUBLIC_OBJECT", `GET ${dirPath}/${file.name}`, "200 OK");
    window.showToast(`Exported ${file.name} from virtual pool`, "success");
  };

  window.downloadDirectoryManifest = function () {
    window.downloadVirtualFile("/pub", "SHA256SUMS.txt");
  };

  // Telemetry Charts & Nodes
  const baseIops = CFG.baseIops || 84200;
  const baseBw = CFG.baseBwGbps || 14.8;
  const netTx = Array.from({ length: 40 }, () => +(baseBw * 0.58 + Math.random() * 4.2).toFixed(1));
  const netRx = Array.from({ length: 40 }, () => +(baseBw * 0.28 + Math.random() * 2.2).toFixed(1));
  const iopsHist = Array.from({ length: 40 }, () => Math.floor(baseIops * 0.88 + Math.random() * 18000));

  function drawCharts() {
    const cc = CFG.chartColors || {};
    const c1 = document.getElementById("canvas-throughput");
    if (c1 && c1.parentElement) {
      c1.width = Math.max(200, c1.parentElement.clientWidth - 16);
      c1.height = Math.max(120, c1.parentElement.clientHeight - 16);
      const ctx = c1.getContext("2d");
      const w = c1.width, h = c1.height;
      ctx.clearRect(0, 0, w, h);
      ctx.strokeStyle = cc.grid || "rgba(251,191,36,0.08)";
      for (let i = 1; i < 4; i++) {
        const y = (h / 4) * i;
        ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
      }
      const maxVal = Math.max(30, baseBw * 2.1);
      const step = w / (netTx.length - 1);
      ctx.beginPath();
      netTx.forEach((v, idx) => {
        const x = idx * step, y = h - (v / maxVal) * (h - 20) - 5;
        if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      });
      ctx.strokeStyle = cc.tx || "#fbbf24";
      ctx.lineWidth = 2.2;
      ctx.stroke();
      ctx.lineTo(w, h); ctx.lineTo(0, h); ctx.closePath();
      const g1 = ctx.createLinearGradient(0, 0, 0, h);
      g1.addColorStop(0, cc.txFill || "rgba(251,191,36,0.32)");
      g1.addColorStop(1, "rgba(0,0,0,0)");
      ctx.fillStyle = g1;
      ctx.fill();

      ctx.beginPath();
      netRx.forEach((v, idx) => {
        const x = idx * step, y = h - (v / maxVal) * (h - 20) - 5;
        if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      });
      ctx.strokeStyle = cc.rx || "#ea580c";
      ctx.lineWidth = 2;
      ctx.stroke();
    }

    const c2 = document.getElementById("canvas-iops");
    if (c2 && c2.parentElement) {
      c2.width = Math.max(200, c2.parentElement.clientWidth - 16);
      c2.height = Math.max(120, c2.parentElement.clientHeight - 16);
      const ctx = c2.getContext("2d");
      const w = c2.width, h = c2.height;
      ctx.clearRect(0, 0, w, h);
      ctx.strokeStyle = cc.grid || "rgba(251,191,36,0.08)";
      for (let i = 1; i < 4; i++) {
        const y = (h / 4) * i;
        ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
      }
      const maxIops = Math.max(160000, baseIops * 1.9);
      const step = w / (iopsHist.length - 1);
      ctx.beginPath();
      iopsHist.forEach((v, idx) => {
        const x = idx * step, y = h - (v / maxIops) * (h - 20) - 5;
        if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      });
      ctx.strokeStyle = cc.iops || "#f97316";
      ctx.lineWidth = 2.2;
      ctx.stroke();
      ctx.lineTo(w, h); ctx.lineTo(0, h); ctx.closePath();
      const g2 = ctx.createLinearGradient(0, 0, 0, h);
      g2.addColorStop(0, cc.iopsFill || "rgba(249,115,22,0.30)");
      g2.addColorStop(1, "rgba(0,0,0,0)");
      ctx.fillStyle = g2;
      ctx.fill();
    }
  }

  window.triggerTelemetrySpike = function () {
    netTx.push(+(baseBw * 1.55).toFixed(1)); netTx.shift();
    netRx.push(+(baseBw * 0.85).toFixed(1)); netRx.shift();
    iopsHist.push(Math.floor(baseIops * 1.65)); iopsHist.shift();
    drawCharts();
    window.showToast("Simulated S3 parallel multipart read burst", "info");
  };

  function renderNodesMatrix() {
    const grid = document.getElementById("nodes-grid");
    if (!grid) return;
    grid.innerHTML = NODES.map((n) => `
      <div class="glass-card node-card">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:6px;">
          <span class="mono accent-soft" style="font-weight:700;font-size:13px;">${esc(n.id)}</span>
          <span class="pill-tag pill-ok">${esc(n.status)}</span>
        </div>
        <div class="mono muted" style="font-size:11px;">${esc(n.role)}</div>
        <div class="node-stats">
          <div class="node-metric"><span>NVMe</span><strong>${esc(n.disks)}</strong></div>
          <div class="node-metric"><span>Temp</span><strong class="accent-soft">${esc(n.temp)}</strong></div>
          <div class="node-metric"><span>CPU</span><strong class="accent">${esc(n.load)}</strong></div>
        </div>
      </div>
    `).join("");
  }

  // API Sandbox
  function getApiPresets() {
    const slug = CFG.slug || "angum";
    const upper = CFG.upperBrand || "ANGUM";
    const dom = CFG.domain || "angum.cloud";
    const ngx = CFG.nginxVer || "1.26.2";
    return {
      cluster_health: {
        status: "HTTP/2 200 OK",
        badgeClass: "pill-ok",
        headers: `Server: nginx/${ngx}\nDate: ${new Date().toUTCString()}\nContent-Type: application/json; charset=utf-8\nX-${CFG.shortBrand}-Node: edge-eu-01.${dom}\nX-${CFG.shortBrand}-Pool-State: ONLINE (RAID-Z2)\nStrict-Transport-Security: max-age=63072000; includeSubDomains; preload`,
        body: JSON.stringify({
          status: "healthy",
          cluster: `${slug}-enterprise-eu-01`,
          version: CFG.version,
          active_nodes: 6,
          zfs_pool: { name: CFG.poolName, state: "ONLINE", scrub_errors: 0, dedup_ratio: "1.48x" },
          timestamp: Math.floor(Date.now() / 1000)
        }, null, 2)
      },
      pub_list: {
        status: "HTTP/2 200 OK",
        badgeClass: "pill-ok",
        headers: `Server: nginx/${ngx}\nContent-Type: application/json; charset=utf-8\nX-${CFG.shortBrand}-Sandbox: ReadOnly-Memory-FS\nCache-Control: public, max-age=60`,
        body: JSON.stringify({
          endpoint: "/pub/",
          mode: "read-only",
          directories: ["docs", "media", "releases", "configs"],
          signature_algorithm: "Ed25519 + SHA-256"
        }, null, 2)
      },
      webdav_propfind: {
        status: "HTTP/2 207 Multi-Status",
        badgeClass: "",
        headers: `Server: nginx/${ngx}\nContent-Type: application/xml; charset="utf-8"\nDAV: 1, 2\nX-${CFG.shortBrand}-WebDAV: v4.2`,
        body: `<?xml version="1.0" encoding="utf-8"?>\n<D:multistatus xmlns:D="DAV:">\n  <D:response>\n    <D:href>/dav/pub/releases/${slug}-cli-v4.2.0-linux-amd64.tar.gz</D:href>\n    <D:propstat>\n      <D:prop>\n        <D:getcontentlength>18452900</D:getcontentlength>\n        <D:getlastmodified>Sat, 28 Nov 2026 18:42:00 GMT</D:getlastmodified>\n      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n</D:multistatus>`
      },
      s3_buckets: {
        status: "HTTP/2 401 Unauthorized",
        badgeClass: "pill-err",
        headers: `Server: nginx/${ngx}\nContent-Type: application/xml\nWWW-Authenticate: AWS4-HMAC-SHA256 Realm="${upper}S3"\nX-Amz-Request-Id: 7F9A2B1C8E4D0012`,
        body: `<?xml version="1.0" encoding="UTF-8"?>\n<Error>\n  <Code>AccessDenied</Code>\n  <Message>AWS4-HMAC-SHA256 signature verification failed or anonymous token lacks s3:ListAllMyBuckets permission.</Message>\n  <Resource>/s3/buckets</Resource>\n  <RequestId>7F9A2B1C8E4D0012</RequestId>\n</Error>`
      },
      admin_mount: {
        status: "HTTP/2 403 Forbidden",
        badgeClass: "pill-err",
        headers: `Server: nginx/${ngx}\nContent-Type: application/json\nX-${CFG.shortBrand}-WAF: BLOCKED-PRIVILEGE-ESCALATION`,
        body: JSON.stringify({
          error: "ERR_WAF_FORBIDDEN",
          code: 403,
          message: "Mounting private ZFS volumes requires a valid administrator mTLS client certificate.",
          logged_to_secops: true
        }, null, 2)
      }
    };
  }

  window.executeApiSandbox = function (notify) {
    const key = document.getElementById("api-endpoint")?.value || "cluster_health";
    const preset = getApiPresets()[key];
    const badge = document.getElementById("api-status-badge");
    if (!preset || !badge) return;
    badge.className = "pill-tag " + preset.badgeClass;
    badge.textContent = preset.status;
    document.getElementById("api-res-headers").textContent = preset.headers;
    document.getElementById("api-res-body").textContent = preset.body;
    document.getElementById("api-latency").textContent = Math.floor(4 + Math.random() * 14) + " ms";
    if (notify) {
      addAuditLogEntry("API_SANDBOX_PROBE", `Endpoint: ${key}`, preset.status);
      window.showToast(`Response received: ${preset.status}`, preset.status.includes("20") ? "success" : "error");
    }
  };

  window.copyApiResponse = function () {
    const body = document.getElementById("api-res-body")?.textContent || "";
    window.copyText(body, "Response payload copied to clipboard");
  };

  // Live clock + telemetry ticker
  function tickTelemetry() {
    const clockEl = document.getElementById("live-clock");
    if (clockEl) clockEl.textContent = new Date().toISOString().slice(11, 19);

    const tx = +(baseBw * 0.58 + Math.random() * 4.2).toFixed(1);
    const rx = +(baseBw * 0.28 + Math.random() * 2.1).toFixed(1);
    const total = (tx + rx).toFixed(1);
    const iops = Math.floor(baseIops * 0.92 + Math.random() * 14000);
    const lat = (0.37 + Math.random() * 0.09).toFixed(2);

    netTx.push(tx); netTx.shift();
    netRx.push(rx); netRx.shift();
    iopsHist.push(iops); iopsHist.shift();

    const setTxt = (id, v) => { const e = document.getElementById(id); if (e) e.textContent = v; };
    setTxt("top-iops", iops.toLocaleString("en-US"));
    setTxt("metric-bandwidth", `${total} Gbps`);
    setTxt("chart-net-val", `${total} Gbps`);
    setTxt("chart-iops-val", `${iops.toLocaleString("en-US")} IOPS`);
    setTxt("chart-lat-val", `${lat} ms`);

    if (document.getElementById("canvas-throughput")) drawCharts();
  }

  window.addEventListener("resize", () => {
    if (document.getElementById("canvas-throughput")) drawCharts();
  });
  window.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      window.closeLoginModal();
      window.closeFilePreview();
    }
  });

  document.addEventListener("DOMContentLoaded", () => {
    tickTelemetry();
    setInterval(tickTelemetry, 1200);
    renderVirtualFS();
    renderNodesMatrix();
    renderAuditLogs();
    window.executeApiSandbox(false);
    const loginModal = document.getElementById("login-modal");
    if (loginModal) loginModal.addEventListener("click", (e) => { if (e.target === loginModal) window.closeLoginModal(); });
    const prevModal = document.getElementById("file-preview-modal");
    if (prevModal) prevModal.addEventListener("click", (e) => { if (e.target === prevModal) window.closeFilePreview(); });
  });
})();
