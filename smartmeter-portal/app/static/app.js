(() => {
  const state = {
    assets: [],
    config: null,
    status: null,
    selectedMp: null,
    selectedChannel: "1-1:1.9.0 G.01",
    resolution: "15m",
    rangeDays: 7,
    customFrom: null,
    customTo: null,
    logs: [],
    logFilter: "",
    sse: null,
  };

  const $ = (id) => document.getElementById(id);

  function fmtNum(v, decimals = 2) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    return Number(v).toLocaleString("de-AT", {
      minimumFractionDigits: decimals,
      maximumFractionDigits: decimals,
    });
  }

  function fmtEur(v) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    return `€ ${fmtNum(v, 2)}`;
  }

  function fmtDate(iso) {
    if (!iso) return "—";
    return String(iso).slice(0, 10);
  }

  function escHtml(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  async function api(path, opts = {}) {
    const res = await fetch(path, {
      headers: { "Content-Type": "application/json", ...(opts.headers || {}) },
      ...opts,
    });
    const text = await res.text();
    let data = {};
    try { data = text ? JSON.parse(text) : {}; } catch { data = { raw: text }; }
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    return data;
  }

  function showFeedback(elId, ok, msg) {
    const el = $(elId);
    el.textContent = msg;
    el.className = `feedback ${ok ? "ok" : "err"}`;
  }

  // ---- Theme ----
  function initTheme() {
    const saved = localStorage.getItem("sm_theme") || "dark";
    document.documentElement.setAttribute("data-theme", saved);
    $("btn-theme").addEventListener("click", () => {
      const cur = document.documentElement.getAttribute("data-theme") === "dark" ? "light" : "dark";
      document.documentElement.setAttribute("data-theme", cur);
      localStorage.setItem("sm_theme", cur);
    });
  }

  // ---- Tabs ----
  function switchTab(name) {
    document.querySelectorAll(".tab").forEach((b) => b.classList.toggle("active", b.dataset.tab === name));
    document.querySelectorAll(".tab-panel").forEach((p) => p.classList.toggle("active", p.id === `tab-${name}`));
    if (name === "analytics") loadAnalytics();
    if (name === "account") loadAccountSection();
  }

  function initTabs() {
    document.querySelectorAll(".tab").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.tab));
    });
    $("btn-goto-settings").addEventListener("click", () => switchTab("settings"));
  }

  // ---- Date Helpers ----
  function isoDaysAgo(days) {
    const d = new Date();
    d.setDate(d.getDate() - days);
    return d.toISOString().slice(0, 10);
  }

  function computeRange() {
    if (state.customFrom || state.customTo) {
      return { from: state.customFrom || "", to: state.customTo || "" };
    }
    if (state.rangeDays === 0) return { from: "", to: "" };
    return { from: isoDaysAgo(state.rangeDays), to: new Date().toISOString().slice(0, 10) };
  }

  // ---- Load Status, Assets, Config ----
  async function loadStatus() {
    const data = await api("/api/status");
    state.status = data;
    $("setup-banner").classList.toggle("hidden", Boolean(data.configured));

    const sync = data.sync || {};
    const pill = $("sync-badge");
    const txt = $("sync-badge-text");
    pill.className = "status-pill";
    if (sync.running) {
      pill.classList.add("pill-running");
      txt.textContent = sync.mode === "backfill" ? "Backfilling..." : "Syncing...";
    } else if (sync.last_status === "ok") {
      pill.classList.add("pill-ok");
      txt.textContent = "Synced";
    } else if (sync.last_status === "error") {
      pill.classList.add("pill-error");
      txt.textContent = "Sync Error";
    } else {
      txt.textContent = "Idle";
    }

    const pb = $("progress-banner");
    if (sync.running) {
      pb.classList.remove("hidden");
      $("progress-label").textContent = sync.progress_label || "Syncing...";
      const total = sync.progress_total || 0;
      const cur = sync.progress_current || 0;
      $("progress-count").textContent = total > 0 ? `${cur} / ${total} windows` : "";
      $("progress-fill").style.width = total > 0 ? `${Math.round((cur / total) * 100)}%` : "35%";
    } else {
      pb.classList.add("hidden");
    }

    renderSyncRuns(data.recent_runs || []);
    return data;
  }

  async function loadAssets() {
    const data = await api("/api/assets");
    state.assets = data.assets || [];

    const mpSelect = $("mp-select");
    const prevMp = state.selectedMp;
    const allMps = [];
    state.assets.forEach((a) => {
      (a.metering_points || []).forEach((mp) => {
        allMps.push({ asset: a, mp });
      });
    });

    mpSelect.innerHTML = "";
    if (!allMps.length) {
      mpSelect.innerHTML = `<option value="">No metering point yet</option>`;
      state.selectedMp = null;
    } else {
      allMps.forEach(({ asset, mp }) => {
        const opt = document.createElement("option");
        opt.value = mp.metering_point;
        opt.textContent = `${asset.assetnumber ? `Anlage ${asset.assetnumber} · ` : ""}${mp.metering_point}`;
        mpSelect.appendChild(opt);
      });
      state.selectedMp = allMps.some((x) => x.mp.metering_point === prevMp) ? prevMp : allMps[0].mp.metering_point;
      mpSelect.value = state.selectedMp;
    }

    populateChannels();
    renderKpis();
    renderAssetCards();
  }

  function findSelectedContext() {
    for (const a of state.assets) {
      for (const mp of a.metering_points || []) {
        if (mp.metering_point === state.selectedMp) return { asset: a, mp };
      }
    }
    return { asset: state.assets[0] || null, mp: null };
  }

  function populateChannels() {
    const { mp } = findSelectedContext();
    const sel = $("channel-select");
    const channels = (mp && mp.channels && mp.channels.length)
      ? mp.channels
      : [{ code: "1-1:1.9.0 G.01", label: "Verbrauch (gemessen)" }];
    sel.innerHTML = "";
    channels.forEach((c) => {
      const opt = document.createElement("option");
      opt.value = c.code;
      opt.textContent = `${c.label} (${c.code})`;
      sel.appendChild(opt);
    });
    if (channels.some((c) => c.code === state.selectedChannel)) {
      sel.value = state.selectedChannel;
    } else {
      state.selectedChannel = channels[0].code;
      sel.value = state.selectedChannel;
    }
  }

  function renderKpis() {
    const { asset, mp } = findSelectedContext();
    const sum = mp?.summary?.consumption;
    const latest = sum?.latest_settled_day || sum?.latest_day;
    $("kpi-latest-day").textContent = latest ? `${fmtNum(latest.value_kwh, 2)} kWh` : "—";
    $("kpi-latest-day-sub").textContent = latest
      ? `${latest.vienna_day} (${latest.settled ? "settled" : "provisional"})`
      : "No readings archived yet";

    $("kpi-month").textContent = sum ? `${fmtNum(sum.month_to_date_kwh, 2)} kWh` : "—";
    $("kpi-month-sub").textContent = sum ? `Year-to-date: ${fmtNum(sum.year_to_date_kwh, 1)} kWh` : "—";

    $("kpi-30d").textContent = sum ? `${fmtNum(sum.rolling_30d_kwh, 1)} kWh` : "—";
    $("kpi-30d-sub").textContent = sum ? `Last 7d: ${fmtNum(sum.rolling_7d_kwh, 1)} kWh` : "—";

    $("kpi-peak").textContent = sum ? `${fmtNum(sum.peak_power_30d_kw, 2)} kW` : "—";
    $("kpi-peak-sub").textContent = sum?.latest_15m
      ? `Latest 15m: ${fmtNum(sum.latest_15m.value_kwh, 3)} kWh`
      : "—";

    $("kpi-partpay").textContent = asset ? fmtEur(asset.part_payment) : "—";
    $("kpi-balance-sub").textContent = asset
      ? `Balance: ${fmtEur(asset.bank_balance)} · Next: ${asset.next_payoff_label || "—"}`
      : "—";

    $("kpi-archived").textContent = sum ? `${sum.intervals_stored.toLocaleString("de-AT")}` : "0";
    $("kpi-archived-sub").textContent = sum && sum.first_day
      ? `${sum.first_day} → ${sum.last_day} (${sum.days_stored}d)`
      : "Waiting for first sync";
  }

  // ---- Main Energy Chart (SVG) ----
  async function loadMainChart() {
    const range = computeRange();
    const mp = state.selectedMp || "";
    const ch = state.selectedChannel;
    const q = new URLSearchParams();
    if (mp) q.set("metering_point", mp);
    if (ch) q.set("channel", ch);
    if (range.from) q.set("from", range.from);
    if (range.to) q.set("to", range.to);

    $("link-csv-15m").href = `/api/export/consumption.csv?${q.toString()}`;
    $("link-csv-daily").href = `/api/export/daily.csv?${q.toString()}`;

    if (!mp) {
      drawEmptySvg($("main-chart"), "No archived data yet. Configure your portal credentials and run Sync.");
      return;
    }

    let points = [];
    if (state.resolution === "15m") {
      const res = await api(`/api/consumption/15m?${q.toString()}`);
      points = (res.intervals || []).map((r) => ({
        label: r.interval_start_local.slice(5, 16).replace("T", " "),
        fullLabel: `${r.interval_start_local.slice(0, 16).replace("T", " ")} → ${r.interval_end_local.slice(11, 16)}`,
        value: r.value_kwh,
        powerKw: r.power_kw,
        level: r.level,
        status: r.status,
        settled: r.settled,
      }));
      $("chart-meta").textContent = `${points.length} quarter-hour intervals (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    } else if (state.resolution === "daily") {
      const res = await api(`/api/consumption/daily?${q.toString()}`);
      points = (res.days || []).map((r) => ({
        label: r.vienna_day.slice(5),
        fullLabel: `${r.vienna_day} (${r.intervals_count}/${r.expected_intervals} intervals)`,
        value: r.value_kwh,
        status: r.status,
        settled: r.settled,
      }));
      $("chart-meta").textContent = `${points.length} days (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    } else {
      const res = await api(`/api/consumption/monthly?metering_point=${encodeURIComponent(mp)}&channel=${encodeURIComponent(ch)}`);
      points = (res.months || []).map((r) => ({
        label: r.month,
        fullLabel: `${r.month} (${r.days_count} days, avg ${fmtNum(r.avg_daily_kwh, 2)} kWh/d)`,
        value: r.value_kwh,
        status: "VALID",
        settled: true,
      }));
      $("chart-meta").textContent = `${points.length} months (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    }

    drawBarChart($("main-chart"), $("chart-tooltip"), points, state.resolution === "15m");
  }

  function drawEmptySvg(svg, message) {
    svg.innerHTML = `<text x="50%" y="50%" text-anchor="middle" fill="var(--muted)" font-size="14">${escHtml(message)}</text>`;
  }

  function drawBarChart(svg, tooltip, points, showPower) {
    if (!points.length) {
      drawEmptySvg(svg, "No readings in selected date range.");
      return;
    }
    const W = 960, H = 320;
    const pad = { top: 20, right: 16, bottom: 38, left: 56 };
    const cw = W - pad.left - pad.right;
    const ch = H - pad.top - pad.bottom;
    const maxVal = Math.max(...points.map((p) => p.value), 0.01) * 1.1;

    let html = "";
    // Horizontal grid + Y labels
    for (let i = 0; i <= 4; i++) {
      const y = pad.top + (ch * i) / 4;
      const val = maxVal * (1 - i / 4);
      html += `<line x1="${pad.left}" y1="${y}" x2="${W - pad.right}" y2="${y}" stroke="var(--border)" stroke-dasharray="3,3" />`;
      html += `<text x="${pad.left - 8}" y="${y + 4}" text-anchor="end" fill="var(--muted)" font-size="11">${fmtNum(val, maxVal < 2 ? 2 : 1)}</text>`;
    }

    const step = cw / points.length;
    const barW = Math.max(1.5, Math.min(28, step * 0.78));
    points.forEach((p, idx) => {
      const bh = Math.max(1, (p.value / maxVal) * ch);
      const x = pad.left + idx * step + (step - barW) / 2;
      const y = pad.top + ch - bh;
      let fill = "var(--accent)";
      if (p.status === "ESTIMATED") fill = "var(--warn)";
      const opacity = p.settled ? "0.92" : "0.45";
      html += `<rect class="bar" data-idx="${idx}" x="${x.toFixed(2)}" y="${y.toFixed(2)}" width="${barW.toFixed(2)}" height="${bh.toFixed(2)}" rx="2" fill="${fill}" fill-opacity="${opacity}" />`;
    });

    // X-axis tick labels (~8 ticks)
    const tickStep = Math.max(1, Math.ceil(points.length / 8));
    for (let i = 0; i < points.length; i += tickStep) {
      const x = pad.left + i * step + step / 2;
      html += `<text x="${x.toFixed(1)}" y="${H - 12}" text-anchor="middle" fill="var(--muted)" font-size="11">${escHtml(points[i].label)}</text>`;
    }

    svg.innerHTML = html;

    svg.onmousemove = (ev) => {
      const rect = svg.getBoundingClientRect();
      const relX = ((ev.clientX - rect.left) / rect.width) * W;
      const idx = Math.floor((relX - pad.left) / step);
      if (idx < 0 || idx >= points.length) {
        tooltip.classList.add("hidden");
        return;
      }
      const p = points[idx];
      tooltip.innerHTML = `
        <strong>${escHtml(p.fullLabel)}</strong><br>
        Energy: <b>${fmtNum(p.value, showPower ? 3 : 2)} kWh</b>
        ${showPower ? `<br>Avg Power: <b>${fmtNum(p.powerKw, 2)} kW</b>` : ""}
        <br>Quality: ${escHtml(p.level || p.status)} · ${p.settled ? "Settled" : "Provisional"}
      `;
      tooltip.classList.remove("hidden");
      const leftPx = Math.min(rect.width - 210, Math.max(8, ev.clientX - rect.left + 12));
      tooltip.style.left = `${leftPx}px`;
      tooltip.style.top = `14px`;
    };
    svg.onmouseleave = () => tooltip.classList.add("hidden");
  }

  // ---- Analytics ----
  async function loadAnalytics() {
    if (!state.selectedMp) {
      drawEmptySvg($("profile-chart"), "No data available.");
      $("analytics-stats").innerHTML = "";
      return;
    }
    const days = $("analytics-days").value;
    const data = await api(
      `/api/analytics/profile?metering_point=${encodeURIComponent(state.selectedMp)}&channel=${encodeURIComponent(state.selectedChannel)}&days=${days}`
    );
    drawProfileChart(data.hourly_profile || []);

    const { asset } = findSelectedContext();
    const ce = data.cost_estimate || {};
    const stats = [
      ["Avg Daily Consumption", `${fmtNum(data.avg_daily_kwh, 2)} kWh/day`],
      ["Baseload (5th pct)", `${fmtNum(data.baseload_w, 0)} W (${fmtNum(data.baseload_kw, 3)} kW)`],
      ["Peak 15m Demand", data.peak_interval ? `${fmtNum(data.peak_interval.power_kw, 2)} kW` : "—"],
      ["Projected Annual", `${fmtNum(data.projected_yearly_kwh, 0)} kWh/yr`],
      ["Est. Monthly Cost", ce.projected_monthly_eur !== undefined ? fmtEur(ce.projected_monthly_eur) : "—"],
      ["Current Teilzahlung", asset ? fmtEur(asset.part_payment) : "—"],
    ];
    $("analytics-stats").innerHTML = stats
      .map(([k, v]) => `<div class="kv-item"><div class="kv-key">${escHtml(k)}</div><div class="kv-val">${escHtml(v)}</div></div>`)
      .join("");
  }

  function drawProfileChart(profile) {
    const svg = $("profile-chart");
    const tooltip = $("profile-tooltip");
    if (!profile.length) {
      drawEmptySvg(svg, "No hourly profile data yet.");
      return;
    }
    const W = 640, H = 280;
    const pad = { top: 20, right: 16, bottom: 34, left: 46 };
    const cw = W - pad.left - pad.right;
    const ch = H - pad.top - pad.bottom;
    const maxKw = Math.max(...profile.map((p) => Math.max(p.weekday_kw, p.weekend_kw)), 0.1) * 1.15;

    let html = "";
    for (let i = 0; i <= 4; i++) {
      const y = pad.top + (ch * i) / 4;
      const val = maxKw * (1 - i / 4);
      html += `<line x1="${pad.left}" y1="${y}" x2="${W - pad.right}" y2="${y}" stroke="var(--border)" stroke-dasharray="3,3" />`;
      html += `<text x="${pad.left - 8}" y="${y + 4}" text-anchor="end" fill="var(--muted)" font-size="11">${fmtNum(val, 2)}</text>`;
    }

    const toPath = (key) => profile.map((p, i) => {
      const x = pad.left + (i / 23) * cw;
      const y = pad.top + ch - (p[key] / maxKw) * ch;
      return `${i === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`;
    }).join(" ");

    html += `<path d="${toPath("weekday_kw")}" fill="none" stroke="var(--accent)" stroke-width="2.5" />`;
    html += `<path d="${toPath("weekend_kw")}" fill="none" stroke="var(--weekend)" stroke-width="2.5" stroke-dasharray="5,3" />`;

    for (let h = 0; h < 24; h += 3) {
      const x = pad.left + (h / 23) * cw;
      html += `<text x="${x.toFixed(1)}" y="${H - 10}" text-anchor="middle" fill="var(--muted)" font-size="11">${String(h).padStart(2, "0")}:00</text>`;
    }
    svg.innerHTML = html;

    svg.onmousemove = (ev) => {
      const rect = svg.getBoundingClientRect();
      const relX = ((ev.clientX - rect.left) / rect.width) * W;
      const h = Math.round(((relX - pad.left) / cw) * 23);
      if (h < 0 || h > 23) { tooltip.classList.add("hidden"); return; }
      const p = profile[h];
      tooltip.innerHTML = `<strong>${p.label}</strong><br>Weekday: <b>${fmtNum(p.weekday_kw, 3)} kW</b><br>Weekend: <b>${fmtNum(p.weekend_kw, 3)} kW</b>`;
      tooltip.classList.remove("hidden");
      tooltip.style.left = `${Math.min(rect.width - 170, Math.max(8, ev.clientX - rect.left + 12))}px`;
      tooltip.style.top = "12px";
    };
    svg.onmouseleave = () => tooltip.classList.add("hidden");
  }

  // ---- Anlage & Verträge ----
  function renderAssetCards() {
    const wrap = $("assets-container");
    if (!state.assets.length) {
      wrap.innerHTML = `<div class="card"><p class="muted">No Anlagen synced yet. Configure your portal credentials and run Sync.</p></div>`;
      return;
    }

    wrap.innerHTML = state.assets.map((a) => {
      const address = [a.street, a.housenumber].filter(Boolean).join(" ") + (a.plz || a.location ? `, ${a.plz} ${a.location}` : "");
      const mpsHtml = (a.metering_points || []).map((mp) => `
        <hr class="divider">
        <h3>Zählpunkt: <code>${escHtml(mp.metering_point)}</code> <span class="badge badge-ok">${escHtml(mp.type_label)}</span></h3>
        <div class="kv-grid">
          <div class="kv-item"><div class="kv-key">Zählernummer (Serial)</div><div class="kv-val">${escHtml(mp.serial_number || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Stromlieferant</div><div class="kv-val">${escHtml(mp.el_name || mp.el || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Netzbetreiber</div><div class="kv-val">${escHtml(mp.nb || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Smart Meter Modus</div><div class="kv-val">${escHtml(mp.sm_group_shortcut || (mp.smart_meter ? "Smart Meter" : "Standard"))}</div></div>
          <div class="kv-item"><div class="kv-key">Lastprofil</div><div class="kv-val">${escHtml(mp.lastprofil_name || mp.lastprofil_code || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Netznutzungs- / Verlustebene</div><div class="kv-val">${escHtml(`${mp.netznutzung_ebene ?? "—"} / ${mp.netzverlust_ebene ?? "—"}`)}</div></div>
          <div class="kv-item"><div class="kv-key">Lieferung seit</div><div class="kv-val">${escHtml(mp.delivery_from || mp.vondat || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Tarif / Arbeitspreis</div><div class="kv-val">${escHtml((mp.tariff_names || []).join(", ") || "—")}</div></div>
        </div>
      `).join("");

      const c = a.contact || {};
      const contactHtml = c.company ? `
        <hr class="divider">
        <h3>Netzbetreiber Kontakt</h3>
        <div class="kv-grid">
          <div class="kv-item"><div class="kv-key">Unternehmen</div><div class="kv-val">${escHtml(c.company)}</div></div>
          <div class="kv-item"><div class="kv-key">Telefon</div><div class="kv-val">${escHtml(c.phonenumber || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">E-Mail</div><div class="kv-val">${escHtml(c.email || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Adresse</div><div class="kv-val">${escHtml(`${c.street || ""} ${c.housenumber || ""}, ${c.plz || ""} ${c.location || ""}`)}</div></div>
        </div>
      ` : "";

      return `
        <div class="card">
          <div class="card-header wrap">
            <div>
              <h2>Anlage ${escHtml(a.assetnumber || a.vertrags_id)} (${escHtml(a.energy_type_label)})</h2>
              <p class="muted">Vertrags-ID: ${escHtml(a.vertrags_id)} · ${escHtml(address)}</p>
            </div>
            <span class="badge ${a.is_active ? "badge-ok" : "badge-warn"}">${a.is_active ? "Aktiv" : "Inaktiv"}</span>
          </div>
          <div class="kv-grid">
            <div class="kv-item"><div class="kv-key">Anlagennummer</div><div class="kv-val">${escHtml(a.assetnumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Vertragsnummer</div><div class="kv-val">${escHtml(a.contractnumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Geschäftspartner / Kundennummer</div><div class="kv-val">${escHtml(a.customernumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Vertragsbeginn</div><div class="kv-val">${escHtml(fmtDate(a.contract_start_at))}</div></div>
            <div class="kv-item"><div class="kv-key">Abrechnungszeitraum</div><div class="kv-val">${escHtml(`${fmtDate(a.billing_from)} – ${fmtDate(a.billing_to)}`)}</div></div>
            <div class="kv-item"><div class="kv-key">Nächste Abrechnung</div><div class="kv-val">${escHtml(a.next_payoff_label || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Teilzahlung / Zahlungsart</div><div class="kv-val">${escHtml(`${fmtEur(a.part_payment)} (${a.payment_typ || "—"})`)}</div></div>
            <div class="kv-item"><div class="kv-key">Kontostand</div><div class="kv-val">${escHtml(fmtEur(a.bank_balance))}</div></div>
          </div>
          ${mpsHtml}
          ${contactHtml}
        </div>
      `;
    }).join("");
  }

  // ---- Konto, Rechnungen, Requests, Messages ----
  async function loadAccountSection() {
    const year = $("ledger-year").value;
    const q = year ? `?year=${encodeURIComponent(year)}` : "";
    const [ledgerRes, invRes, reqRes, msgRes] = await Promise.all([
      api(`/api/account/ledger${q}`),
      api("/api/invoices"),
      api("/api/requests"),
      api("/api/messages"),
    ]);

    $("link-csv-ledger").href = `/api/export/ledger.csv${q}`;
    const rows = ledgerRes.ledger || [];
    if (!year) {
      const years = [...new Set(rows.map((r) => String(r.entry_date || "").slice(0, 4)).filter((y) => /^\d{4}$/.test(y)))].sort().reverse();
      const sel = $("ledger-year");
      const cur = sel.value;
      sel.innerHTML = `<option value="">All Years</option>` + years.map((y) => `<option value="${y}">${y}</option>`).join("");
      sel.value = cur;
    }

    $("ledger-tbody").innerHTML = rows.length
      ? rows.map((r) => `
        <tr>
          <td>${escHtml(fmtDate(r.entry_date))}</td>
          <td>${escHtml(r.document_number)}</td>
          <td><span class="badge">${escHtml(r.document_typ)}</span></td>
          <td>${escHtml(r.book_entry_text)}</td>
          <td class="num">${r.soll ? fmtEur(r.soll) : "—"}</td>
          <td class="num">${r.haben ? fmtEur(r.haben) : "—"}</td>
          <td>${escHtml(fmtDate(r.expire_date))}</td>
        </tr>`).join("")
      : `<tr><td colspan="7" class="muted">No account postings found.</td></tr>`;

    const invs = invRes.invoices || [];
    $("invoices-list").innerHTML = invs.length
      ? invs.map((i) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(fmtDate(i.invoice_date))} · #${escHtml(i.invoice_number || i.invoice_key)}</div><div class="kv-val">${i.amount !== null ? fmtEur(i.amount) : "—"} (${i.total_usage !== null ? `${fmtNum(i.total_usage, 1)} kWh` : "—"})</div></div>`).join("")
      : "No invoices issued yet.";

    const reqs = reqRes.requests || [];
    $("requests-list").innerHTML = reqs.length
      ? reqs.map((r) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(r.release_type || "Consent")} · ${escHtml(r.metering_interval)}</div><div class="kv-val">${escHtml(r.inquiry_name || r.request_id)}</div></div>`).join("")
      : "No active EEG/EDL data-sharing consents.";

    const msgs = msgRes.messages || [];
    $("messages-list").innerHTML = msgs.length
      ? msgs.map((m) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(fmtDate(m.created_at))} · ${escHtml(m.category)}</div><div class="kv-val">${escHtml(m.subject)}</div></div>`).join("")
      : "No portal messages.";
  }

  // ---- Config & Settings ----
  async function loadConfig() {
    const cfg = await api("/api/config");
    state.config = cfg;
    $("app-title").textContent = cfg.ui?.title || "Smart Meter Portal";
    $("app-subtitle").textContent = `${cfg.portal?.provider_name || "WPO"} · ${cfg.portal?.host || ""}`;

    $("cipher-badge").textContent = cfg.credentials?.cipher || "Encrypted";
    $("s-portal-host").value = cfg.portal?.host || "";
    $("s-portal-base").value = cfg.portal?.base_path || "/bkp";
    $("s-portal-provider").value = cfg.portal?.provider_name || "";
    $("s-portal-email").value = cfg.credentials?.portal_email || "";
    $("s-portal-password").value = "";
    $("pw-status").textContent = cfg.credentials?.has_portal_password ? "Stored (encrypted)" : "Not set";
    $("pw-status").className = `badge ${cfg.credentials?.has_portal_password ? "badge-ok" : ""}`;
    $("s-sync-interval").value = cfg.portal?.sync_interval_minutes ?? 120;
    $("s-lookback-days").value = cfg.portal?.lookback_days ?? 4;
    $("s-settling-hour").value = cfg.portal?.settling_hour_vienna ?? 12;
    $("s-auto-backfill").checked = Boolean(cfg.portal?.auto_backfill_on_first_sync);

    // Tariff
    $("t-energy").value = cfg.tariff?.energy_price_eur_kwh ?? 0.16;
    $("t-grid").value = cfg.tariff?.grid_price_eur_kwh ?? 0.08;
    $("t-fixed").value = cfg.tariff?.fixed_monthly_eur ?? 12.0;
    $("t-vat").value = cfg.tariff?.vat_percent ?? 20.0;

    // MQTT
    const mqtt = cfg.exporters?.mqtt || {};
    $("s-mqtt-enabled").checked = Boolean(mqtt.enabled);
    $("s-mqtt-host").value = mqtt.host || "";
    $("s-mqtt-port").value = mqtt.port ?? 1883;
    $("s-mqtt-user").value = mqtt.username || "";
    $("s-mqtt-pass").value = "";
    $("mqtt-pw-status").textContent = cfg.credentials?.has_mqtt_password ? "Stored" : "Not set";
    $("s-mqtt-disc").value = mqtt.discovery_prefix || "homeassistant";
    $("s-mqtt-topic").value = mqtt.topic_prefix || "smartmeter_portal";
    $("s-mqtt-tls").checked = Boolean(mqtt.use_tls);
    $("s-mqtt-retain").checked = mqtt.retain !== false;

    // InfluxDB
    const inf = cfg.exporters?.influxdb || {};
    $("s-influx-enabled").checked = Boolean(inf.enabled);
    $("s-influx-version").value = inf.version || "v2";
    $("s-influx-meas").value = inf.measurement || "smartmeter_energy";
    $("s-influx-url").value = inf.url || "";
    $("s-influx-org").value = inf.org || "";
    $("s-influx-bucket").value = inf.version === "v1" ? (inf.database || "smartmeter") : (inf.bucket || "smartmeter");
    $("s-influx-token").value = "";
    $("influx-tok-status").textContent = cfg.credentials?.has_influxdb_token ? "Stored" : "Not set";
    $("s-influx-user").value = inf.username || "";
    $("s-influx-pass").value = "";

    renderSnippets();
  }

  function renderSnippets() {
    const origin = window.location.origin;
    const hostPort = window.location.host;
    $("ha-snippet").textContent = `rest:
  - resource: ${origin}/api/homeassistant/summary
    scan_interval: 1800
    sensor:
      - name: "Smart Meter Total Consumption"
        value_template: "{{ value_json.primary.consumption.total_archived_kwh }}"
        unit_of_measurement: "kWh"
        device_class: energy
        state_class: total_increasing
      - name: "Smart Meter Latest Day"
        value_template: "{{ value_json.primary.consumption.latest_settled_day.value_kwh }}"
        unit_of_measurement: "kWh"
        device_class: energy`;

    $("prom-snippet").textContent = `scrape_configs:
  - job_name: "smartmeter_portal"
    scrape_interval: 60s
    metrics_path: /metrics
    static_configs:
      - targets: ["${hostPort}"]`;

    const endpoints = [
      ["Prometheus Metrics", "/metrics"],
      ["Health Check", "/healthz"],
      ["Assets & Contracts JSON", "/api/assets"],
      ["15-Min Consumption JSON", "/api/consumption/15m"],
      ["Daily Totals JSON", "/api/consumption/daily"],
      ["Monthly Rollup JSON", "/api/consumption/monthly"],
      ["Hourly Analytics JSON", "/api/analytics/profile?days=30"],
      ["Account Ledger JSON", "/api/account/ledger"],
      ["Home Assistant Summary JSON", "/api/homeassistant/summary"],
      ["Home Assistant Hourly Stats", "/api/homeassistant/statistics"],
      ["Export 15-Min CSV", "/api/export/consumption.csv"],
      ["Export Daily CSV", "/api/export/daily.csv"],
      ["Export Ledger CSV", "/api/export/ledger.csv"],
    ];
    $("endpoint-list").innerHTML = endpoints
      .map(([name, path]) => `<div class="endpoint-item"><span>${escHtml(name)}</span><a href="${path}" target="_blank">${escHtml(path)}</a></div>`)
      .join("");
  }

  // ---- Live Logs (SSE) ----
  function renderLogs() {
    const box = $("log-console");
    const filt = state.logFilter;
    const filtered = filt ? state.logs.filter((l) => l.level === filt) : state.logs;
    box.innerHTML = filtered
      .map((l) => `<div class="log-line log-${escHtml(l.level)}">${escHtml(l.ts.slice(11, 19))} [${escHtml(l.level)}] ${escHtml(l.message)}</div>`)
      .join("");
    box.scrollTop = box.scrollHeight;
  }

  function renderSyncRuns(runs) {
    $("runs-tbody").innerHTML = runs.length
      ? runs.map((r) => `
        <tr>
          <td>#${r.id}</td>
          <td>${escHtml((r.started_at || "").replace("T", " ").slice(0, 19))}</td>
          <td>${escHtml(r.trigger)}</td>
          <td><span class="badge ${r.status === "ok" ? "badge-ok" : (r.status === "error" ? "badge-warn" : "")}">${escHtml(r.status)}</span></td>
          <td class="num">${r.intervals_upserted}</td>
          <td class="num">${r.days_updated}</td>
          <td>${escHtml(r.message)}</td>
        </tr>`).join("")
      : `<tr><td colspan="7" class="muted">No sync runs yet.</td></tr>`;
  }

  function connectSse() {
    if (state.sse) state.sse.close();
    const es = new EventSource("/api/logs/stream");
    es.addEventListener("log", (ev) => {
      try {
        const entry = JSON.parse(ev.data);
        if (!state.logs.some((x) => x.id === entry.id)) {
          state.logs.push(entry);
          if (state.logs.length > 400) state.logs.shift();
          renderLogs();
        }
      } catch { /* ignore */ }
    });
    state.sse = es;
  }

  // ---- Event Bindings ----
  function bindEvents() {
    $("mp-select").addEventListener("change", (e) => {
      state.selectedMp = e.target.value;
      populateChannels();
      renderKpis();
      loadMainChart();
    });
    $("channel-select").addEventListener("change", (e) => {
      state.selectedChannel = e.target.value;
      loadMainChart();
    });

    $("res-toggle").addEventListener("click", (e) => {
      const btn = e.target.closest("button");
      if (!btn) return;
      state.resolution = btn.dataset.res;
      $("res-toggle").querySelectorAll("button").forEach((b) => b.classList.toggle("active", b === btn));
      loadMainChart();
    });

    $("range-presets").addEventListener("click", (e) => {
      const btn = e.target.closest("button");
      if (!btn) return;
      state.rangeDays = Number(btn.dataset.days);
      state.customFrom = null;
      state.customTo = null;
      $("filter-from").value = "";
      $("filter-to").value = "";
      $("range-presets").querySelectorAll("button").forEach((b) => b.classList.toggle("active", b === btn));
      loadMainChart();
    });

    $("btn-apply-range").addEventListener("click", () => {
      state.customFrom = $("filter-from").value || null;
      state.customTo = $("filter-to").value || null;
      $("range-presets").querySelectorAll("button").forEach((b) => b.classList.remove("active"));
      loadMainChart();
    });

    $("analytics-days").addEventListener("change", () => loadAnalytics());
    $("ledger-year").addEventListener("change", () => loadAccountSection());

    $("log-level-filter").addEventListener("change", (e) => {
      state.logFilter = e.target.value;
      renderLogs();
    });
    $("btn-clear-logs").addEventListener("click", () => {
      state.logs = [];
      renderLogs();
    });

    $("btn-sync-now").addEventListener("click", async () => {
      try {
        await api("/api/sync", { method: "POST", body: JSON.stringify({}) });
        await loadStatus();
      } catch (err) {
        alert(`Sync could not start: ${err.message}`);
      }
    });

    $("portal-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            portal: {
              host: $("s-portal-host").value,
              base_path: $("s-portal-base").value,
              provider_name: $("s-portal-provider").value,
              sync_interval_minutes: Number($("s-sync-interval").value),
              lookback_days: Number($("s-lookback-days").value),
              settling_hour_vienna: Number($("s-settling-hour").value),
              auto_backfill_on_first_sync: $("s-auto-backfill").checked,
            },
            credentials: {
              portal_email: $("s-portal-email").value,
              portal_password: $("s-portal-password").value,
            },
          }),
        });
        await loadConfig();
        await loadStatus();
        showFeedback("portal-feedback", true, "Portal settings & encrypted credentials saved.");
      } catch (err) {
        showFeedback("portal-feedback", false, err.message);
      }
    });

    $("btn-test-portal").addEventListener("click", async () => {
      showFeedback("portal-feedback", true, "Testing portal login...");
      try {
        const res = await api("/api/portal/test", { method: "POST", body: "{}" });
        const summary = (res.assets || []).map((a) => `Anlage ${a.anlagennummer} (${a.metering_points.join(", ")})`).join("; ");
        showFeedback("portal-feedback", true, `Authenticated OK! Found ${res.assets_found} Anlage(n): ${summary}`);
      } catch (err) {
        showFeedback("portal-feedback", false, `Login failed: ${err.message}`);
      }
    });

    $("btn-run-backfill").addEventListener("click", async () => {
      try {
        const startDate = $("backfill-start").value || null;
        await api("/api/backfill", { method: "POST", body: JSON.stringify({ start_date: startDate }) });
        showFeedback("portal-feedback", true, "Full historic backfill started! Watch progress above or in Live Logs.");
        await loadStatus();
      } catch (err) {
        showFeedback("portal-feedback", false, err.message);
      }
    });

    $("tariff-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      await api("/api/config", {
        method: "POST",
        body: JSON.stringify({
          tariff: {
            energy_price_eur_kwh: Number($("t-energy").value),
            grid_price_eur_kwh: Number($("t-grid").value),
            fixed_monthly_eur: Number($("t-fixed").value),
            vat_percent: Number($("t-vat").value),
          },
        }),
      });
      await loadConfig();
      await loadAnalytics();
    });

    $("mqtt-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            exporters: {
              mqtt: {
                enabled: $("s-mqtt-enabled").checked,
                host: $("s-mqtt-host").value,
                port: Number($("s-mqtt-port").value),
                username: $("s-mqtt-user").value,
                discovery_prefix: $("s-mqtt-disc").value,
                topic_prefix: $("s-mqtt-topic").value,
                use_tls: $("s-mqtt-tls").checked,
                retain: $("s-mqtt-retain").checked,
              },
            },
            credentials: { mqtt_password: $("s-mqtt-pass").value },
          }),
        });
        await loadConfig();
        showFeedback("mqtt-feedback", true, "MQTT Discovery settings saved.");
      } catch (err) {
        showFeedback("mqtt-feedback", false, err.message);
      }
    });

    $("btn-test-mqtt").addEventListener("click", async () => {
      showFeedback("mqtt-feedback", true, "Publishing MQTT Discovery payloads...");
      try {
        const res = await api("/api/exporters/mqtt/test", { method: "POST", body: "{}" });
        showFeedback("mqtt-feedback", true, `Published ${res.published_topics} retained topics to ${res.broker}.`);
      } catch (err) {
        showFeedback("mqtt-feedback", false, `MQTT error: ${err.message}`);
      }
    });

    $("influx-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const ver = $("s-influx-version").value;
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            exporters: {
              influxdb: {
                enabled: $("s-influx-enabled").checked,
                version: ver,
                measurement: $("s-influx-meas").value,
                url: $("s-influx-url").value,
                org: $("s-influx-org").value,
                bucket: $("s-influx-bucket").value,
                database: $("s-influx-bucket").value,
                username: $("s-influx-user").value,
              },
            },
            credentials: {
              influxdb_token: $("s-influx-token").value,
              influxdb_password: $("s-influx-pass").value,
            },
          }),
        });
        await loadConfig();
        showFeedback("influx-feedback", true, "InfluxDB settings saved.");
      } catch (err) {
        showFeedback("influx-feedback", false, err.message);
      }
    });

    const pushInflux = async (full) => {
      showFeedback("influx-feedback", true, full ? "Pushing full archive to InfluxDB..." : "Pushing recent data to InfluxDB...");
      try {
        const res = await api("/api/exporters/influxdb/test", {
          method: "POST",
          body: JSON.stringify({ full_history: full, from: full ? null : isoDaysAgo(7) }),
        });
        showFeedback("influx-feedback", true, `Wrote ${res.points_written} data points to InfluxDB (${res.version}).`);
      } catch (err) {
        showFeedback("influx-feedback", false, `InfluxDB error: ${err.message}`);
      }
    };
    $("btn-test-influx").addEventListener("click", () => pushInflux(false));
    $("btn-push-influx-all").addEventListener("click", () => pushInflux(true));
  }

  // ---- Boot & Polling ----
  async function boot() {
    initTheme();
    initTabs();
    bindEvents();
    connectSse();

    await Promise.all([loadConfig(), loadStatus(), loadAssets()]);
    await loadMainChart();

    let wasRunning = Boolean(state.status?.sync?.running);
    setInterval(async () => {
      try {
        const st = await loadStatus();
        const isRunning = Boolean(st.sync?.running);
        if (wasRunning && !isRunning) {
          await loadAssets();
          await loadMainChart();
        }
        wasRunning = isRunning;
      } catch { /* ignore transient poll errors */ }
    }, 3000);
  }

  boot().catch((err) => console.error("Boot failed:", err));
})();
