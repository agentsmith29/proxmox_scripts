/* Proxmox VE Dynamic Landing Page — Reactive Client (Zero Dependencies) */

(() => {
  "use strict";

  const POLL_INTERVAL_MS = 10000;

  const state = {
    snapshot: null,
    filter: "all",
    search: "",
    showHidden: false,
    offlineCollapsed: localStorage.getItem("pve_landing_offline_collapsed") === "1",
    rescanning: false,
    pollTimer: null,
  };

  // Crisp self-contained SVG icon paths (24x24 viewBox) — zero external icon CDN needed.
  const ICONS = {
    proxmox: '<path d="M5 7l7 5-7 5M19 7l-7 5 7 5" stroke="currentColor" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>',
    home: '<path d="M3 10.5L12 3l9 7.5V20a1 1 0 01-1 1h-5v-6H9v6H4a1 1 0 01-1-1v-9.5z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    shield: '<path d="M12 3l7 3v5c0 4.5-3 8.3-7 10-4-1.7-7-5.5-7-10V6l7-3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M9.5 12l1.8 1.8 3.7-3.8" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    vpn: '<rect x="5" y="10" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 10V7a4 4 0 118 0v3" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/><circle cx="12" cy="15" r="1.4" fill="currentColor"/>',
    media: '<rect x="3" y="5" width="18" height="14" rx="2.5" stroke="currentColor" stroke-width="1.9"/><path d="M10 9.5l5 2.5-5 2.5v-5z" fill="currentColor"/>',
    download: '<path d="M12 4v11m0 0l-4-4m4 4l4-4M4 17v2a1 1 0 001 1h14a1 1 0 001-1v-2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    cloud: '<path d="M7 18h10a4 4 0 00.8-7.9A5.5 5.5 0 007.2 8.2 3.8 3.8 0 007 18z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    dashboard: '<rect x="3" y="3" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="13.5" y="3" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="3" y="13.5" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="13.5" y="13.5" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/>',
    network: '<circle cx="12" cy="5" r="2.2" stroke="currentColor" stroke-width="1.9"/><circle cx="6" cy="18" r="2.2" stroke="currentColor" stroke-width="1.9"/><circle cx="18" cy="18" r="2.2" stroke="currentColor" stroke-width="1.9"/><path d="M12 7.2V12m0 0l-4.8 4.2M12 12l4.8 4.2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/>',
    activity: '<path d="M3 12h4l2.5-6 4 12 2.5-6H21" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    container: '<path d="M12 3l8 4.5v9L12 21l-8-4.5v-9L12 3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M12 12l8-4.5M12 12v9M12 12L4 7.5" stroke="currentColor" stroke-width="1.8"/>',
    vm: '<rect x="3" y="4" width="18" height="12" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 20h8M12 16v4" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/>',
    server: '<rect x="4" y="4" width="16" height="6.5" rx="1.5" stroke="currentColor" stroke-width="1.9"/><rect x="4" y="13.5" width="16" height="6.5" rx="1.5" stroke="currentColor" stroke-width="1.9"/><circle cx="8" cy="7.25" r="1" fill="currentColor"/><circle cx="8" cy="16.75" r="1" fill="currentColor"/>',
    storage: '<ellipse cx="12" cy="6" rx="7" ry="3" stroke="currentColor" stroke-width="1.9"/><path d="M5 6v6c0 1.7 3.1 3 7 3s7-1.3 7-3V6M5 12v6c0 1.7 3.1 3 7 3s7-1.3 7-3v-6" stroke="currentColor" stroke-width="1.9"/>',
    backup: '<path d="M4 12a8 8 0 102.3-5.6L4 8.5M4 4v4.5h4.5M12 8v4l2.5 2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    lock: '<rect x="5" y="10" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 10V7a4 4 0 118 0v3" stroke="currentColor" stroke-width="1.9"/>',
    photo: '<rect x="3" y="5" width="18" height="14" rx="2" stroke="currentColor" stroke-width="1.9"/><circle cx="8.5" cy="10" r="1.5" fill="currentColor"/><path d="M5 17l4.5-4.5 3.5 3 2.5-2.5L19 17" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
    code: '<path d="M8 8l-4 4 4 4M16 8l4 4-4 4M13.5 6l-3 12" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    document: '<path d="M6 3h8l4 4v14H6V3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M14 3v4h4M9 12h6M9 16h6" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>',
    sync: '<path d="M4 12a8 8 0 0113.7-5.6L20 8.5M20 4v4.5h-4.5M20 12a8 8 0 01-13.7 5.6L4 15.5M4 20v-4.5h4.5" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
    camera: '<rect x="3" y="7" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M17 10.5l4-2.5v8l-4-2.5" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    flow: '<circle cx="6" cy="6" r="2.5" stroke="currentColor" stroke-width="1.9"/><circle cx="18" cy="18" r="2.5" stroke="currentColor" stroke-width="1.9"/><path d="M8.5 6H13a2 2 0 012 2v8a2 2 0 002 2" stroke="currentColor" stroke-width="1.9"/>',
    spark: '<path d="M12 3l2.2 6.8L21 12l-6.8 2.2L12 21l-2.2-6.8L3 12l6.8-2.2L12 3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    globe: '<circle cx="12" cy="12" r="9" stroke="currentColor" stroke-width="1.9"/><path d="M3.5 12h17M12 3a13 13 0 010 18M12 3a13 13 0 000 18" stroke="currentColor" stroke-width="1.6"/>',
  };

  const els = {
    hostTitle: document.getElementById("host-title"),
    pveVersionBadge: document.getElementById("pve-version-badge"),
    hostNodeMeta: document.getElementById("host-node-meta"),
    hostCpu: document.getElementById("host-cpu"),
    hostRam: document.getElementById("host-ram"),
    hostUptime: document.getElementById("host-uptime"),
    proxmoxLink: document.getElementById("proxmox-link"),
    searchInput: document.getElementById("search-input"),
    countAll: document.getElementById("count-all"),
    countOnline: document.getElementById("count-online"),
    countOffline: document.getElementById("count-offline"),
    countHidden: document.getElementById("count-hidden"),
    btnRescan: document.getElementById("btn-rescan"),
    rescanIcon: document.getElementById("rescan-icon"),
    btnAddCustom: document.getElementById("btn-add-custom"),
    btnShowHidden: document.getElementById("btn-show-hidden"),
    btnTheme: document.getElementById("btn-theme"),
    errorBanner: document.getElementById("error-banner"),
    errorBannerText: document.getElementById("error-banner-text"),
    onlineSection: document.getElementById("online-section"),
    onlineGrid: document.getElementById("online-grid"),
    sectionOnlineCount: document.getElementById("section-online-count"),
    nowebSection: document.getElementById("running-noweb-section"),
    nowebGrid: document.getElementById("noweb-grid"),
    sectionNowebCount: document.getElementById("section-noweb-count"),
    offlineSection: document.getElementById("offline-section"),
    offlineGrid: document.getElementById("offline-grid"),
    offlineToggle: document.getElementById("offline-toggle"),
    sectionOfflineCount: document.getElementById("section-offline-count"),
    emptyState: document.getElementById("empty-state"),
    emptyStateMsg: document.getElementById("empty-state-msg"),
    lastUpdated: document.getElementById("last-updated"),
    editModal: document.getElementById("edit-modal"),
    editForm: document.getElementById("edit-form"),
    editModalTitle: document.getElementById("edit-modal-title"),
    editModalSubtitle: document.getElementById("edit-modal-subtitle"),
    editServiceId: document.getElementById("edit-service-id"),
    editName: document.getElementById("edit-name"),
    editCategory: document.getElementById("edit-category"),
    editUrl: document.getElementById("edit-url"),
    editPort: document.getElementById("edit-port"),
    editPath: document.getElementById("edit-path"),
    editSlug: document.getElementById("edit-slug"),
    editHidden: document.getElementById("edit-hidden"),
    btnResetOverride: document.getElementById("btn-reset-override"),
    customModal: document.getElementById("custom-modal"),
    customForm: document.getElementById("custom-form"),
    customName: document.getElementById("custom-name"),
    customCategory: document.getElementById("custom-category"),
    customUrl: document.getElementById("custom-url"),
    customSlug: document.getElementById("custom-slug"),
    toast: document.getElementById("toast"),
  };

  function showToast(message) {
    els.toast.textContent = message;
    els.toast.classList.add("visible");
    window.clearTimeout(showToast._timer);
    showToast._timer = window.setTimeout(() => {
      els.toast.classList.remove("visible");
    }, 2600);
  }

  function formatBytes(bytes) {
    if (!bytes || bytes <= 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    let val = bytes;
    let idx = 0;
    while (val >= 1024 && idx < units.length - 1) {
      val /= 1024;
      idx += 1;
    }
    return `${val.toFixed(val >= 10 || idx < 2 ? 0 : 1)} ${units[idx]}`;
  }

  function formatUptime(seconds) {
    if (!seconds || seconds <= 0) return "--";
    const days = Math.floor(seconds / 86400);
    const hours = Math.floor((seconds % 86400) / 3600);
    const mins = Math.floor((seconds % 3600) / 60);
    if (days > 0) return `${days}d ${hours}h`;
    if (hours > 0) return `${hours}h ${mins}m`;
    return `${mins}m`;
  }

  function formatDisplayAddress(svc) {
    if (svc.primary_url) {
      try {
        const u = new URL(svc.primary_url);
        const defaultPort = (u.protocol === "http:" && !u.port) || (u.protocol === "https:" && !u.port);
        const schemePrefix = u.protocol === "https:" ? "https://" : "";
        const portPart = defaultPort ? "" : `:${u.port}`;
        const pathPart = u.pathname && u.pathname !== "/" ? u.pathname : "";
        return `${schemePrefix}${u.hostname}${portPart}${pathPart}`;
      } catch (_err) {
        return svc.primary_url;
      }
    }
    if (svc.ip) return svc.ip;
    return "IP unknown";
  }

  function createSvgIcon(iconKey) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    svg.setAttribute("viewBox", "0 0 24 24");
    svg.setAttribute("width", "22");
    svg.setAttribute("height", "22");
    svg.setAttribute("fill", "none");
    svg.innerHTML = ICONS[iconKey] || ICONS.container;
    return svg;
  }

  function applyTheme(theme) {
    document.documentElement.setAttribute("data-theme", theme);
    localStorage.setItem("pve_landing_theme", theme);
  }

  function initTheme() {
    const saved = localStorage.getItem("pve_landing_theme");
    if (saved === "light" || saved === "dark") {
      applyTheme(saved);
    }
  }

  function matchesSearch(svc, q) {
    if (!q) return true;
    const haystack = [
      svc.display_name,
      svc.name,
      svc.slug,
      svc.category,
      svc.ip,
      svc.primary_url,
      svc.page_title,
      svc.vmid !== null && svc.vmid !== undefined ? String(svc.vmid) : "",
      ...(svc.tags || []),
    ]
      .filter(Boolean)
      .join(" ")
      .toLowerCase();
    return haystack.includes(q);
  }

  function buildServiceCard(svc, readOnly) {
    const isOnline = svc.state === "online";
    const isNoWeb = svc.state === "running_no_web";
    const isOffline = svc.state === "offline";

    const card = document.createElement("article");
    card.className = `service-card ${isOnline ? "is-online" : isNoWeb ? "is-noweb" : "is-offline"}`;
    if (isOffline) {
      card.setAttribute("aria-disabled", "true");
    }

    // Header row: icon, title/subtitle, status pill
    const top = document.createElement("div");
    top.className = "card-top";

    const iconWrap = document.createElement("div");
    iconWrap.className = "service-icon";
    const accent = /^#[0-9a-fA-F]{6}$/.test(svc.accent || "") ? svc.accent : "#6366f1";
    iconWrap.style.color = accent;
    iconWrap.style.background = `${accent}1f`;
    iconWrap.style.borderColor = `${accent}44`;
    iconWrap.appendChild(createSvgIcon(svc.icon));

    const heading = document.createElement("div");
    heading.className = "card-heading";

    const titleRow = document.createElement("div");
    titleRow.className = "card-title-row";

    const titleEl = document.createElement("h3");
    titleEl.className = "card-title";
    titleEl.textContent = svc.display_name || svc.name;
    titleEl.title = svc.display_name || svc.name;
    titleRow.appendChild(titleEl);

    const subtitleEl = document.createElement("p");
    subtitleEl.className = "card-subtitle";
    const usefulPageTitle =
      isOnline &&
      svc.page_title &&
      svc.page_title.toLowerCase() !== (svc.display_name || "").toLowerCase()
        ? svc.page_title
        : svc.category;
    subtitleEl.textContent = usefulPageTitle || "Service";
    subtitleEl.title = usefulPageTitle || "";

    heading.appendChild(titleRow);
    heading.appendChild(subtitleEl);

    const badges = document.createElement("div");
    badges.className = "card-badges";

    const statusPill = document.createElement("span");
    statusPill.className = `status-pill ${isOnline ? "online" : isNoWeb ? "noweb" : "offline"}`;
    const dot = document.createElement("span");
    dot.className = `dot ${isOnline ? "dot-online" : isNoWeb ? "dot-amber" : "dot-offline"}`;
    statusPill.appendChild(dot);
    statusPill.appendChild(
      document.createTextNode(isOnline ? "Online" : isNoWeb ? "No Web UI" : "Stopped")
    );
    badges.appendChild(statusPill);

    if (isOnline && svc.latency_ms) {
      const lat = document.createElement("span");
      lat.className = "latency";
      lat.textContent = `${svc.latency_ms} ms`;
      badges.appendChild(lat);
    }

    top.appendChild(iconWrap);
    top.appendChild(heading);
    top.appendChild(badges);
    card.appendChild(top);

    // Primary Redirect / Disabled Address Bar
    const targetBar = document.createElement("div");
    targetBar.className = "target-bar";

    const displayAddr = formatDisplayAddress(svc);

    if (isOnline && svc.redirect_enabled && svc.primary_url) {
      const link = document.createElement("a");
      link.className = "target-link";
      link.href = svc.redirect_path || `/go/${encodeURIComponent(svc.slug)}`;
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      link.title = `Open ${svc.display_name} (${svc.primary_url})`;

      const textSpan = document.createElement("span");
      textSpan.className = "target-link-text";
      textSpan.textContent = displayAddr;

      const arrow = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      arrow.setAttribute("viewBox", "0 0 20 20");
      arrow.setAttribute("width", "14");
      arrow.setAttribute("height", "14");
      arrow.setAttribute("fill", "none");
      arrow.setAttribute("stroke", "currentColor");
      arrow.setAttribute("stroke-width", "2");
      arrow.innerHTML = '<path d="M7 13L13 7M8 7h5v5" stroke-linecap="round" stroke-linejoin="round"/>';

      link.appendChild(textSpan);
      link.appendChild(arrow);
      targetBar.appendChild(link);

      const copyBtn = document.createElement("button");
      copyBtn.type = "button";
      copyBtn.className = "mini-btn";
      copyBtn.title = `Copy ${svc.primary_url}`;
      copyBtn.setAttribute("aria-label", "Copy URL");
      copyBtn.innerHTML =
        '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
        '<rect x="7" y="7" width="9" height="9" rx="1.5"/>' +
        '<path d="M13 7V5.5A1.5 1.5 0 0011.5 4h-6A1.5 1.5 0 004 5.5v6A1.5 1.5 0 005.5 13H7"/>' +
        "</svg>";
      copyBtn.addEventListener("click", async () => {
        try {
          await navigator.clipboard.writeText(svc.primary_url);
          showToast(`Copied ${svc.primary_url}`);
        } catch (_err) {
          showToast(svc.primary_url);
        }
      });
      targetBar.appendChild(copyBtn);
    } else {
      const disabledBox = document.createElement("div");
      disabledBox.className = "target-disabled";
      disabledBox.setAttribute("aria-disabled", "true");

      const textSpan = document.createElement("span");
      textSpan.className = "target-link-text";
      textSpan.textContent = isNoWeb
        ? `${svc.ip || "Running"} · no HTTP/S port`
        : displayAddr;

      const labelSpan = document.createElement("span");
      labelSpan.textContent = isNoWeb ? "Unreachable" : "Disabled";
      disabledBox.appendChild(textSpan);
      disabledBox.appendChild(labelSpan);
      targetBar.appendChild(disabledBox);
    }

    card.appendChild(targetBar);

    // Secondary discovered live ports (e.g. :443 HTTPS on Pi-hole, :4357 Observer on HAOS)
    const extraEndpoints = isOnline
      ? (svc.endpoints || []).slice(1).filter((ep) => ep && ep.live)
      : [];
    if (extraEndpoints.length > 0) {
      const altRow = document.createElement("div");
      altRow.className = "alt-ports";
      for (const ep of extraEndpoints.slice(0, 3)) {
        const chip = document.createElement("a");
        chip.className = "port-chip";
        chip.href = `/go/${encodeURIComponent(svc.slug)}/${ep.port}`;
        chip.target = "_blank";
        chip.rel = "noopener noreferrer";
        chip.title = ep.title ? `${ep.title} (${ep.url})` : ep.url;
        chip.textContent = `${(ep.scheme || "http").toUpperCase()} :${ep.port}`;
        altRow.appendChild(chip);
      }
      card.appendChild(altRow);
    }

    // Footer metadata strip
    const meta = document.createElement("div");
    meta.className = "card-meta";

    const metaTags = document.createElement("div");
    metaTags.className = "meta-tags";

    const idTag = document.createElement("span");
    idTag.className = "id-tag";
    if (svc.kind === "lxc") {
      idTag.textContent = `CT ${svc.vmid}`;
    } else if (svc.kind === "qemu") {
      idTag.textContent = `VM ${svc.vmid}`;
    } else {
      idTag.textContent = "EXT";
    }
    metaTags.appendChild(idTag);

    if (svc.lock) {
      const lockTag = document.createElement("span");
      lockTag.className = "lock-tag";
      lockTag.textContent = `lock: ${svc.lock}`;
      metaTags.appendChild(lockTag);
    }

    if (svc.hidden) {
      const hiddenTag = document.createElement("span");
      hiddenTag.className = "lock-tag";
      hiddenTag.textContent = "hidden";
      metaTags.appendChild(hiddenTag);
    }

    if (isOnline && svc.slug) {
      const slugHint = document.createElement("span");
      slugHint.className = "slug-hint";
      slugHint.textContent = `/${svc.slug}`;
      slugHint.title = `Direct redirect: ${window.location.origin}/${svc.slug}`;
      metaTags.appendChild(slugHint);
    }

    const metaRight = document.createElement("div");
    metaRight.className = "meta-right";

    if ((isOnline || isNoWeb) && svc.mem_max > 0) {
      const usage = document.createElement("span");
      usage.className = "usage-text";
      usage.textContent = `${svc.cpu_percent.toFixed(0)}% · ${formatBytes(svc.mem_used)}`;
      usage.title = `CPU ${svc.cpu_percent}% | RAM ${formatBytes(svc.mem_used)} / ${formatBytes(svc.mem_max)} | Uptime ${formatUptime(svc.uptime)}`;
      metaRight.appendChild(usage);
    }

    if (!readOnly) {
      const editBtn = document.createElement("button");
      editBtn.type = "button";
      editBtn.className = "edit-trigger";
      editBtn.title = svc.kind === "custom" ? "Delete custom service" : "Customize service override";
      editBtn.setAttribute("aria-label", editBtn.title);

      if (svc.kind === "custom") {
        editBtn.innerHTML =
          '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
          '<path d="M5 6h10M8 6V4h4v2M6.5 6l.7 10h5.6l.7-10" stroke-linecap="round" stroke-linejoin="round"/>' +
          "</svg>";
        editBtn.addEventListener("click", () => deleteCustomService(svc));
      } else {
        editBtn.innerHTML =
          '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
          '<path d="M13.5 3.5l3 3L7 16H4v-3l9.5-9.5z" stroke-linejoin="round"/>' +
          "</svg>";
        editBtn.addEventListener("click", () => openEditModal(svc));
      }
      metaRight.appendChild(editBtn);
    }

    meta.appendChild(metaTags);
    meta.appendChild(metaRight);
    card.appendChild(meta);

    return card;
  }

  function render() {
    const snap = state.snapshot;
    if (!snap) return;

    const host = snap.host || {};
    const summary = snap.summary || {};
    const readOnly = Boolean(snap.read_only);

    const nodeName = host.node || "proxmox";
    els.hostTitle.textContent = snap.page_title || "Proxmox Homelab";
    document.title = `${nodeName} — ${snap.page_title || "Proxmox Landing Page"}`;
    els.pveVersionBadge.textContent = host.version ? `PVE ${host.version}` : "PVE";
    els.hostNodeMeta.textContent = `${nodeName} · ${host.ip || "pve"}:${host.port || 8006}`;
    els.hostCpu.textContent = `${Number(host.cpu_percent || 0).toFixed(1)}%`;
    els.hostRam.textContent = host.mem_total
      ? `${formatBytes(host.mem_used)} / ${formatBytes(host.mem_total)}`
      : "--";
    els.hostUptime.textContent = formatUptime(host.uptime);
    if (host.url) {
      els.proxmoxLink.href = host.url;
    }

    els.btnAddCustom.classList.toggle("hidden", readOnly);
    const hiddenCount = Number(summary.hidden || 0);
    els.countHidden.textContent = String(hiddenCount);
    els.btnShowHidden.classList.toggle("hidden", hiddenCount === 0 && !state.showHidden);
    els.btnShowHidden.classList.toggle("active", state.showHidden);

    if (snap.error) {
      els.errorBannerText.textContent = `Proxmox API notice: ${snap.error} (showing last known state)`;
      els.errorBanner.classList.remove("hidden");
    } else {
      els.errorBanner.classList.add("hidden");
    }

    const allServices = snap.services || [];
    const q = state.search.trim().toLowerCase();
    const filtered = allServices.filter((svc) => matchesSearch(svc, q));

    const onlineList = filtered.filter((s) => s.state === "online");
    const nowebList = filtered.filter((s) => s.state === "running_no_web");
    const offlineList = filtered.filter((s) => s.state === "offline");

    els.countAll.textContent = String(allServices.length);
    els.countOnline.textContent = String(
      allServices.filter((s) => s.state === "online" || s.state === "running_no_web").length
    );
    els.countOffline.textContent = String(allServices.filter((s) => s.state === "offline").length);

    const showOnline = state.filter === "all" || state.filter === "online";
    const showOffline = state.filter === "all" || state.filter === "offline";

    // Render Active Services
    els.onlineGrid.replaceChildren(...onlineList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionOnlineCount.textContent = String(onlineList.length);
    els.onlineSection.classList.toggle("hidden", !showOnline || onlineList.length === 0);

    // Render Running without Web UI
    els.nowebGrid.replaceChildren(...nowebList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionNowebCount.textContent = String(nowebList.length);
    els.nowebSection.classList.toggle("hidden", !showOnline || nowebList.length === 0);

    // Render Offline / Disabled Services
    els.offlineGrid.replaceChildren(...offlineList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionOfflineCount.textContent = String(offlineList.length);
    els.offlineSection.classList.toggle("hidden", !showOffline || offlineList.length === 0);
    updateOfflineCollapseUI();

    const visibleCount =
      (showOnline ? onlineList.length + nowebList.length : 0) +
      (showOffline ? offlineList.length : 0);
    els.emptyState.classList.toggle("hidden", visibleCount > 0);
    if (visibleCount === 0) {
      els.emptyStateMsg.textContent = q
        ? `No services matched "${state.search.trim()}".`
        : "No services in this filter.";
    }

    updateTimestamp();
  }

  function updateOfflineCollapseUI() {
    const collapsed = state.offlineCollapsed && state.filter !== "offline" && !state.search.trim();
    els.offlineGrid.classList.toggle("is-collapsed", collapsed);
    els.offlineToggle.classList.toggle("collapsed", collapsed);
    els.offlineToggle.setAttribute("aria-expanded", String(!collapsed));
  }

  function updateTimestamp() {
    const snap = state.snapshot;
    if (!snap || !snap.scanned_at) {
      els.lastUpdated.textContent = "Scanning…";
      return;
    }
    const ago = Math.max(0, Math.floor(Date.now() / 1000) - snap.scanned_at);
    const agoText = ago < 3 ? "just now" : `${ago}s ago`;
    els.lastUpdated.textContent = `Updated ${agoText} (${snap.scan_duration_ms || 0} ms)`;
  }

  async function fetchSnapshot() {
    const url = state.showHidden ? "/api/services?include_hidden=1" : "/api/services";
    try {
      const res = await fetch(url, { cache: "no-store" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      state.snapshot = await res.json();
      render();
    } catch (err) {
      els.errorBannerText.textContent = `Could not reach landing page API: ${err.message}`;
      els.errorBanner.classList.remove("hidden");
    }
  }

  async function triggerRescan() {
    if (state.rescanning) return;
    state.rescanning = true;
    els.btnRescan.disabled = true;
    els.rescanIcon.classList.add("spinning");
    try {
      const res = await fetch("/api/rescan", { method: "POST" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      if (state.showHidden) {
        await fetchSnapshot();
      } else {
        state.snapshot = await res.json();
        render();
      }
      showToast("Discovery scan completed");
    } catch (err) {
      showToast(`Rescan failed: ${err.message}`);
    } finally {
      state.rescanning = false;
      els.btnRescan.disabled = false;
      els.rescanIcon.classList.remove("spinning");
    }
  }

  function openEditModal(svc) {
    const ov = svc.override || {};
    els.editServiceId.value = svc.id;
    els.editModalTitle.textContent = `Customize ${svc.display_name || svc.name}`;
    els.editModalSubtitle.textContent = `${svc.kind.toUpperCase()} ${svc.vmid} · ${svc.ip || "No IP detected"}`;
    els.editName.value = ov.display_name || "";
    els.editCategory.value = ov.category || "";
    els.editUrl.value = ov.url || "";
    els.editPort.value = ov.port || "";
    els.editPath.value = ov.path || "";
    els.editSlug.value = ov.slug || "";
    els.editHidden.checked = Boolean(svc.hidden);
    els.btnResetOverride.classList.toggle("hidden", !svc.has_override);
    els.editModal.showModal();
  }

  async function submitEditForm(ev) {
    ev.preventDefault();
    const id = els.editServiceId.value;
    const payload = {
      display_name: els.editName.value.trim(),
      category: els.editCategory.value.trim(),
      url: els.editUrl.value.trim(),
      port: els.editPort.value.trim(),
      path: els.editPath.value.trim(),
      slug: els.editSlug.value.trim(),
      hidden: els.editHidden.checked,
    };
    try {
      const res = await fetch(`/api/overrides/${encodeURIComponent(id)}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      els.editModal.close();
      await fetchSnapshot();
      showToast("Saved service settings");
    } catch (err) {
      showToast(`Save failed: ${err.message}`);
    }
  }

  async function resetOverride() {
    const id = els.editServiceId.value;
    try {
      const res = await fetch(`/api/overrides/${encodeURIComponent(id)}`, { method: "DELETE" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      els.editModal.close();
      await fetchSnapshot();
      showToast("Restored automatic discovery");
    } catch (err) {
      showToast(`Reset failed: ${err.message}`);
    }
  }

  async function submitCustomForm(ev) {
    ev.preventDefault();
    const payload = {
      display_name: els.customName.value.trim(),
      category: els.customCategory.value.trim(),
      url: els.customUrl.value.trim(),
      slug: els.customSlug.value.trim(),
    };
    try {
      const res = await fetch("/api/custom", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      els.customForm.reset();
      els.customCategory.value = "Networking & DNS";
      els.customModal.close();
      await fetchSnapshot();
      showToast(`Added ${payload.display_name}`);
    } catch (err) {
      showToast(`Could not add link: ${err.message}`);
    }
  }

  async function deleteCustomService(svc) {
    try {
      const res = await fetch(`/api/custom/${encodeURIComponent(svc.id)}`, { method: "DELETE" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      await fetchSnapshot();
      showToast(`Removed ${svc.display_name}`);
    } catch (err) {
      showToast(`Remove failed: ${err.message}`);
    }
  }

  function bindEvents() {
    els.searchInput.addEventListener("input", () => {
      state.search = els.searchInput.value;
      render();
    });

    document.querySelectorAll(".filter-pill").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.filter = btn.dataset.filter || "all";
        document.querySelectorAll(".filter-pill").forEach((b) => {
          const active = b === btn;
          b.classList.toggle("active", active);
          b.setAttribute("aria-selected", String(active));
        });
        render();
      });
    });

    els.btnRescan.addEventListener("click", triggerRescan);
    els.btnAddCustom.addEventListener("click", () => els.customModal.showModal());
    els.btnShowHidden.addEventListener("click", () => {
      state.showHidden = !state.showHidden;
      fetchSnapshot();
    });
    els.btnTheme.addEventListener("click", () => {
      const cur = document.documentElement.getAttribute("data-theme") || "dark";
      applyTheme(cur === "dark" ? "light" : "dark");
    });

    const toggleOffline = () => {
      state.offlineCollapsed = !state.offlineCollapsed;
      localStorage.setItem("pve_landing_offline_collapsed", state.offlineCollapsed ? "1" : "0");
      updateOfflineCollapseUI();
    };
    els.offlineToggle.addEventListener("click", toggleOffline);
    els.offlineToggle.addEventListener("keydown", (ev) => {
      if (ev.key === "Enter" || ev.key === " ") {
        ev.preventDefault();
        toggleOffline();
      }
    });

    els.editForm.addEventListener("submit", submitEditForm);
    els.btnResetOverride.addEventListener("click", resetOverride);
    els.customForm.addEventListener("submit", submitCustomForm);

    document.querySelectorAll("[data-close-modal]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const modal = document.getElementById(btn.dataset.closeModal);
        if (modal) modal.close();
      });
    });

    document.addEventListener("keydown", (ev) => {
      if (ev.key === "/" && document.activeElement !== els.searchInput && !els.editModal.open && !els.customModal.open) {
        ev.preventDefault();
        els.searchInput.focus();
      } else if (ev.key === "Escape" && document.activeElement === els.searchInput) {
        els.searchInput.value = "";
        state.search = "";
        els.searchInput.blur();
        render();
      }
    });

    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") {
        fetchSnapshot();
      }
    });
  }

  function startPolling() {
    window.setInterval(() => {
      if (document.visibilityState === "visible") {
        fetchSnapshot();
      }
    }, POLL_INTERVAL_MS);
    window.setInterval(updateTimestamp, 5000);
  }

  initTheme();
  bindEvents();
  fetchSnapshot();
  startPolling();
})();
