import { useState, useEffect, useRef, ReactNode } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { openUrl } from "@tauri-apps/plugin-opener";
import Icon from "./Icon";
import SetupScreen from "./SetupScreen";
import RedirectsView from "./RedirectsView";
import ResultBar, { Outcome, ResultTab, Status } from "./ResultBar";
import { ActionButton, Fact, MoreMenu, MenuItem } from "./ClientProfile";
import { Acts, RunResult, Spec, applyOutcome, describe, judge, runningOutcome } from "./outcomes";
import "./App.css";

// The visual language, window chrome, result bar and building blocks are shared with the
// mandos GUI (~/git/mandos/mandos-gui) — change them there and here together.
// German UI: the production site is "LIVE", updates are "Update" (never "Produktion" /
// "Aktualisieren").

interface ClientEntry {
  name: string;
  registered: boolean; // false = mandos has access, wpsite doesn't know it yet
  team_name: string;     // the team's name for this server ("" = private / unknown)
  customer_id: string;   // "" = no customer
  customer: string;      // the customer's name as shown here
  customer_team: string; // … and in the team
}

// The sidebar's clients by customer, each group where its first server is. Only a
// customer with several servers gets a heading of its own.
function byCustomer(clients: ClientEntry[]): ClientEntry[][] {
  const groups: ClientEntry[][] = [];
  for (const c of clients) {
    const g = c.customer_id ? groups.find((g) => g[0].customer_id === c.customer_id) : undefined;
    if (g) g.push(c); else groups.push([c]);
  }
  return groups;
}
// Small next to a name: what else it is called (customer, the team's name).
const otherNames = (name: string, others: string[]) => [...new Set(others.filter((o) => o && o !== name))].join(" · ");

interface SiteStatus {
  name: string;
  state: string;     // running | stopped (no container) | exited | … — from `wpsite status`
  url: string;       // http://<host>
  admin_url: string; // set only for running (reachable) sites
}

interface ClientInfo {
  domain: string;
  ssh: string;
  backups: string[]; // complete on-disk backup ids, newest first
  built_from: string; // backup id the replica was built from ("" = unknown / not built)
}

type View = "client" | "dev" | "clone" | "redirects" | "new" | "system" | "orphans";

interface Confirm {
  title: string;
  lead: ReactNode;
  note: string;
  word: string;    // what has to be typed
  button: string;
  run: () => void;
}

// A DNS-label-safe site name (mirrors the CLI's _valid_site_name).
const SITE_NAME_RE = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/;
const NEW_PHP = ["8.4", "8.3", "8.2", "8.1"]; // first = WPSITE_NEW_PHP_DEFAULT
const noAutofix = { autoCorrect: "off", autoCapitalize: "off", autoComplete: "off", spellCheck: false } as const;

// Backup ids are capture timestamps: YYYYMMDD_HHMMSS(-permanent).
function backupDate(id: string): Date | null {
  const m = id.match(/^(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})/);
  return m ? new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]) : null;
}
function backupLabel(id: string): string {
  const d = backupDate(id);
  if (!d) return id;
  const days = Math.floor((Date.now() - d.getTime()) / 86400000);
  const when = d.toLocaleString("de-DE", { day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" });
  const ago = days <= 0 ? "heute" : days === 1 ? "gestern" : `vor ${days} Tagen`;
  return `${when} (${ago})${id.endsWith("-permanent") ? " · dauerhaft" : ""}`;
}

function App() {
  const [clients, setClients] = useState<ClientEntry[]>([]);
  const [devSites, setDevSites] = useState<string[]>([]);
  // Local folders of clients mandos no longer has; "Behalten" hides one for this session.
  const [orphans, setOrphans] = useState<{ id: string; name: string }[]>([]);
  const [keptOrphans, setKeptOrphans] = useState<string[]>([]);
  const [siteStatuses, setSiteStatuses] = useState<SiteStatus[]>([]);
  const statusesRef = useRef<SiteStatus[]>([]);
  statusesRef.current = siteStatuses;
  const [error, setError] = useState<string | null>(null);

  const [view, setView] = useState<View>("system");
  const [selected, setSelected] = useState<string | null>(null);
  const [info, setInfo] = useState<ClientInfo | null>(null);

  const [logs, setLogs] = useState<string>("");
  const [isRunning, setIsRunning] = useState<boolean>(false);
  const runningRef = useRef(false);
  const [runningTarget, setRunningTarget] = useState<string | null>(null);
  const [result, setResult] = useState<Outcome | null>(null);
  const [tab, setTab] = useState<ResultTab>("result");
  // Per site + action: how its last run ended (the dot on the buttons).
  const [marks, setMarks] = useState<Record<string, Status>>({});
  const markOf = (action: string) => (selected ? marks[`${selected}:${action}`] : undefined);
  // The streaming command in flight: its output so far, and who waits for the end.
  const pending = useRef<{ out: string; done: (r: RunResult) => void } | null>(null);
  const [tick, setTick] = useState(0); // bumped after every command → reload page data

  // First-run onboarding gate: null while checking, true → setup screen, false → app.
  const [needsSetup, setNeedsSetup] = useState<boolean | null>(null);
  const needsSetupRef = useRef<boolean | null>(null);
  needsSetupRef.current = needsSetup;

  const [confirm, setConfirm] = useState<Confirm | null>(null);
  const [confirmInput, setConfirmInput] = useState("");

  // Forms
  const [cloneName, setCloneName] = useState("");
  const [cloneBackup, setCloneBackup] = useState("");
  const [newName, setNewName] = useState("");
  const [newPhp, setNewPhp] = useState(NEW_PHP[0]);
  const [injFrom, setInjFrom] = useState("");
  const [injSlug, setInjSlug] = useState("");
  const [injActivate, setInjActivate] = useState(true);

  // Self-update (GitHub Releases): checked once at start; installing restarts the app.
  const [update, setUpdate] = useState<{ version: string; current: string } | null>(null);
  const [updating, setUpdating] = useState(false);

  const log = (s: string) => setLogs((p) => p + s);

  // ---- derived site state ---------------------------------------------------

  const clientNames = clients.map((c) => c.name);
  const statusOf = (n: string | null) => (n ? siteStatuses.find((s) => s.name === n) : undefined);
  const st = statusOf(selected);
  const built = !!st;
  const running = st?.state === "running";
  const entry = clients.find((c) => c.name === selected);
  const unregistered = !!entry && !entry.registered;
  const backups = info?.backups || [];
  const visibleOrphans = orphans.filter((o) => !keptOrphans.includes(o.id));
  // Is the replica the newest backup? A rehearsal on an older one plans another run than
  // apply would. "-permanent" is only a retention flag, the same backup.
  const idBase = (id: string) => id.replace(/-permanent$/, "");
  const builtFrom = info?.built_from || "";
  const replica: "none" | "current" | "stale" | "unknown" =
    !built ? "none"
    : !builtFrom ? "unknown"
    : backups[0] && idBase(builtFrom) !== idBase(backups[0]) ? "stale"
    : "current";

  // ---- data loading -----------------------------------------------------------

  const refreshSites = async () => {
    try {
      const [cl, dv] = await Promise.all([
        invoke<ClientEntry[]>("get_clients"),
        invoke<string[]>("get_dev_sites"),
      ]);
      setClients(cl);
      setDevSites(dv);
      setError(null);
      // A site that vanished (destroyed, forgotten) drops its page.
      setSelected((prev) => (prev && (cl.some((c) => c.name === prev) || dv.includes(prev)) ? prev : null));
    } catch (err: any) {
      setError(err.toString());
    }
    invoke<{ id: string; name: string }[]>("get_orphans").then(setOrphans).catch(() => setOrphans([]));
    // Built/running state: best-effort — a docker hiccup only drops the dots.
    invoke<SiteStatus[]>("get_site_statuses").then(setSiteStatuses).catch(() => setSiteStatuses([]));
  };

  useEffect(() => {
    if (!selected) setView((v) => (v === "client" || v === "dev" || v === "clone" || v === "redirects" ? "system" : v));
  }, [selected]);

  // The client page's facts (domain, SSH target, backups) — reloaded after every command.
  useEffect(() => {
    setInfo(null);
    if (!selected || view === "dev" || view === "new" || view === "system" || view === "orphans") return;
    let stale = false;
    invoke<ClientInfo>("get_client_info", { client: selected }).then((i) => { if (!stale) setInfo(i); }).catch(() => {});
    return () => { stale = true; };
  }, [selected, view === "dev", tick]);

  const checkSetup = async (): Promise<boolean> => {
    try {
      const s = await invoke<{ complete: boolean }>("get_setup_status");
      setNeedsSetup(!s.complete);
      return s.complete;
    } catch {
      setNeedsSetup(true); // can't even ask → setup surfaces the missing prerequisites
      return false;
    }
  };

  useEffect(() => {
    invoke<{ version: string; current: string } | null>("check_update").then(setUpdate).catch(() => {});
    (async () => {
      if (await checkSetup()) {
        refreshSites();
        invoke("prefetch_if_needed").catch(() => {}); // first launch: warm the offline caches
      }
    })();
  }, []);

  const installUpdate = async () => {
    setUpdating(true);
    try {
      await invoke("install_update"); // restarts the app on success
    } catch (err: any) {
      log(`\n[Update] ${err}\n`);
      setUpdating(false);
    }
  };

  // Backend event stream (logs + finished with the exit code). The `cancelled` guard
  // prevents the React.StrictMode double-listener (which doubles every logged line).
  useEffect(() => {
    let cancelled = false;
    const unlisteners: Array<() => void> = [];
    async function setup() {
      const un1 = await listen<string>("wpsite-log", (e) => {
        setLogs((p) => p + e.payload);
        if (pending.current) pending.current.out += e.payload;
      });
      const un2 = await listen<number | null>("wpsite-finished", (e) => {
        const p = pending.current;
        pending.current = null;
        runningRef.current = false;
        setIsRunning(false);
        setRunningTarget(null);
        p?.done({ code: e.payload ?? null, output: p.out });
        if (needsSetupRef.current) {
          // Onboarding: the only command is `wpsite setup` — once complete, load the app.
          checkSetup().then((done) => {
            if (done) { refreshSites(); invoke("prefetch_if_needed").catch(() => {}); }
          });
        } else {
          refreshSites();
          setTick((n) => n + 1);
        }
      });
      if (cancelled) { un1(); un2(); return; }
      unlisteners.push(un1, un2);
    }
    setup();
    return () => { cancelled = true; unlisteners.forEach((u) => u()); };
  }, []);

  // ---- running commands -------------------------------------------------------

  const showTerminal = () => setTab("term");
  const open = (url: string) => openUrl(url).catch((err) => log(`\n[Fehler] Browser konnte nicht geöffnet werden: ${err}\n`));
  const openAdmin = (name: string) => {
    const s = statusesRef.current.find((x) => x.name === name);
    if (s?.admin_url) open(s.admin_url);
    else if (s?.url) open(s.url);
  };

  // Streams one wpsite command. The result bar shows "running" at once and the judged
  // outcome at the end — the default judgement, or the caller's (`judgeWith`).
  const run = async (
    cmd: string,
    target: string | null,
    extra: string[] = [],
    opts: { judgeWith?: (spec: Spec, r: RunResult, act: Acts) => Outcome; mark?: string } = {},
  ): Promise<RunResult | null> => {
    if (runningRef.current) return null;
    runningRef.current = true;
    setIsRunning(true);
    setRunningTarget(target);
    const spec = describe(cmd, target, extra);
    setResult(runningOutcome(spec));
    const done = new Promise<RunResult>((resolve) => { pending.current = { out: "", done: resolve }; });
    try {
      await invoke("run_wpsite_command", { cmd, client: target, extra: extra.length ? extra : null });
    } catch (err: any) {
      pending.current = null;
      runningRef.current = false;
      setIsRunning(false);
      setRunningTarget(null);
      log(`\n[GUI-Fehler] Befehl konnte nicht gestartet werden: ${err}\n`);
      setResult({ status: "err", context: spec.context, title: "Der Befehl konnte nicht gestartet werden", text: String(err) });
      return null;
    }
    const r = await done;
    const act: Acts = {
      terminal: showTerminal,
      retry: () => run(cmd, target, extra, opts),
      test: target && clientNames.includes(target) ? () => run("test", target) : undefined,
    };
    const o = opts.judgeWith ? opts.judgeWith(spec, r, act) : judge(spec, r, act);
    setResult(o);
    const mark = opts.mark ?? cmd.split(" ")[0];
    if (target) setMarks((m) => ({ ...m, [`${target}:${mark}`]: o.status }));
    return r;
  };

  // Commands whose success card offers the obvious next step.
  const withOpen = (name: string) => (spec: Spec, r: RunResult, act: Acts) =>
    judge(spec, r, act, { ok: [{ label: "Backend öffnen", icon: "dashboard", onClick: () => openAdmin(name) }] });

  const doBuild = (name: string) => run("build", name, [], { judgeWith: withOpen(name) });
  const doStart = (name: string) => run("start", name, [], { judgeWith: withOpen(name) });
  const doStop = (name: string) => run("stop", name);
  const doDb = (name: string) => run("db", name);
  const doBackup = (name: string) => run("backup", name);
  const doTest = (name: string) => run("test", name);
  const doReview = (name: string) => run("review", name);
  const doReport = (name: string) => run("report", name);
  const doUpgrade = (name: string) => run("upgrade", name, [], {
    judgeWith: (spec, r, act) => judge(spec, r, act, {
      ok: [{ label: "Vergleich ansehen", icon: "compare", onClick: () => doReview(name) }],
      err: [{ label: "Vergleich ansehen", icon: "compare", ghost: true, onClick: () => doReview(name) }],
    }),
  });
  const doApplyCheck = (name: string) => run("apply", name, ["--check"], { mark: "apply-check" });
  const doApply = (name: string) => run("apply", name, [], {
    judgeWith: (spec, r, act) => applyOutcome(spec, r, {
      ...act, report: () => doReport(name), maintenance: () => run("maintenance", name, ["status"]),
    }),
  });

  const ask = (c: Confirm) => { setConfirm(c); setConfirmInput(""); };
  const askApply = (name: string) => ask({
    title: "Update LIVE",
    lead: <>Das geprobte Update wird jetzt auf dem <strong>LIVE-Server</strong> von <strong>{name}</strong> ausgeführt.</>,
    note: "wpsite prüft den Server vorab, legt eine WP-Staging-Sicherung und ein frisches Backup an, schaltet den Wartungsmodus ein und prüft am Ende jede Seite. Vorher immer lokal mit „Update proben“ testen!",
    word: name, button: "Update LIVE starten", run: () => doApply(name),
  });
  const askDestroy = (name: string, dev: boolean) => ask({
    title: dev ? "Dev-Seite entfernen" : "Lokale Kopie entfernen",
    lead: <>Du bist dabei, <strong>{name}</strong> {dev ? "vollständig zu entfernen" : "auf diesem Mac zu entfernen"}.</>,
    note: dev
      ? "Container, Datenbank, Proxy-Route und der Eintrag der Dev-Seite gehen verloren."
      : "Container, Datenbank und Proxy-Route der lokalen Kopie gehen verloren. Die Backups und die LIVE-Seite bleiben unberührt – „Bauen“ stellt die Kopie jederzeit wieder her.",
    word: name, button: "Entfernen", run: () => run("destroy", name),
  });

  // ---- navigation ---------------------------------------------------------------

  const go = (v: View, name: string | null = selected) => { setSelected(name); setView(v); };
  const selectClient = (n: string) => go("client", n);
  const selectDev = (n: string) => go("dev", n);

  const openClone = () => {
    if (!selected) return;
    setCloneName(`${selected}-dev`);
    setCloneBackup("");
    setView("clone");
  };

  const nameTaken = (n: string) => clientNames.includes(n) || devSites.includes(n);
  const nameProblem = (n: string): string | null =>
    n.length === 0 ? null
    : !SITE_NAME_RE.test(n) ? "Nur Kleinbuchstaben, Ziffern und Bindestriche (nicht am Anfang/Ende)."
    : nameTaken(n) ? `„${n}“ ist bereits als Kunde oder Dev-Seite vergeben.`
    : null;

  const submitClone = async () => {
    if (!selected || !cloneName || nameProblem(cloneName) || backups.length === 0) return;
    const name = cloneName, source = selected;
    const extra = [name, ...(cloneBackup ? ["--backup", cloneBackup] : [])];
    const r = await run("clone", source, extra, { judgeWith: withOpen(name) });
    if (r?.code === 0) go("dev", name);
  };

  const submitNew = async () => {
    if (!newName || nameProblem(newName)) return;
    const name = newName;
    const extra = [name, ...(newPhp !== NEW_PHP[0] ? ["--php", newPhp] : [])];
    const r = await run("new", null, extra, { judgeWith: withOpen(name) });
    if (r?.code === 0) { setNewName(""); go("dev", name); }
  };

  const submitInject = () => {
    if (!selected) return;
    const extra: string[] = [];
    if (injFrom.trim()) extra.push("--from", injFrom.trim());
    if (injSlug.trim()) extra.push("--slug", injSlug.trim());
    if (injActivate) extra.push("--activate");
    run("inject", selected, extra);
  };

  // ---- small render helpers -----------------------------------------------------

  const statusBadge = isRunning
    ? <div className="status-badge running"><span className="spinner" />Befehl läuft</div>
    : <div className="status-badge idle"><span className="dot" />Bereit</div>;

  const stateBadge = (s?: SiteStatus) =>
    !s ? <span className="state-badge off">nicht gebaut</span>
    : s.state === "running" ? <span className="state-badge on">läuft</span>
    : <span className="state-badge stopped">gestoppt</span>;

  const siteItem = (name: string, dev: boolean, extraClass = "", tip?: string, sub = "") => {
    const s = statusOf(name);
    const active = selected === name && (dev ? view === "dev" : view !== "dev" && view !== "new" && view !== "system" && view !== "orphans");
    const iconName = dev ? (s ? "science" : "science_line") : (s ? "folder" : "folder_line");
    return (
      <li key={`${dev ? "d" : "c"}:${name}`}>
        <button className={`nav-item ${active ? "active" : ""} ${extraClass}`} onClick={() => (dev ? selectDev(name) : selectClient(name))}
          title={tip || (s ? (s.state === "running" ? "Lokale Kopie läuft" : "Lokale Kopie gestoppt") : "Noch keine lokale Kopie")}>
          <span className="client-icon"><Icon name={iconName} /></span>
          <span className="client-name">{name}{sub && <span className="nav-sub">{sub}</span>}</span>
          {runningTarget === name
            ? <span className="nav-spinner spinner" title="Befehl läuft" />
            : s?.state === "running" && (
              <span className="open-site-inline" role="button" tabIndex={-1} title={`Backend im Browser öffnen (${s.admin_url || s.url})`}
                onClick={(e) => { e.stopPropagation(); openAdmin(name); }}>
                <span className="running-dot" /><Icon name="open_in_new" size={14} />
              </span>
            )}
        </button>
      </li>
    );
  };

  // The main local-copy action, by state: open it / start it / build it.
  const primaryLocal = (name: string, dev: boolean) =>
    running ? (
      <ActionButton icon="dashboard" label="Backend öffnen" disabled={false}
        tip={`Öffnet das WordPress-Backend der ${dev ? "Dev-Seite" : "lokalen Kopie"} im Browser. Login: wpsite / wpsite`}
        onClick={() => openAdmin(name)} />
    ) : built ? (
      <ActionButton icon="play_arrow" label="Starten" cmd={`wpsite start ${name}`} disabled={isRunning} mark={markOf("start")}
        tip="Startet die gestoppte Seite wieder. Alle Daten sind noch da." onClick={() => doStart(name)} />
    ) : (
      <ActionButton icon="construction" label="Lokale Kopie bauen" cmd={`wpsite build ${name}`} disabled={isRunning || backups.length === 0}
        mark={markOf("build")}
        tip={backups.length === 0 ? "Es gibt noch kein Backup – erst „Backup erstellen“." : "Baut aus dem neuesten Backup eine lokale Kopie unter .test – ein paar Minuten."}
        onClick={() => doBuild(name)} />
    );

  // ---- page heads ----------------------------------------------------------------

  const headerTitle: Record<View, string> = {
    client: "", dev: "",
    clone: `Als Dev-Seite klonen`,
    redirects: `Weiterleitungen`,
    new: "Neue Dev-Seite",
    system: "System & Dienste",
    orphans: "Verwaiste Daten",
  };
  const headerSubtitle: Record<View, string> = {
    client: "", dev: "",
    clone: `Aus einem Backup von ${selected} eine eigene Spielwiese bauen – ohne Verbindung zum Live-Server`,
    redirects: `.htaccess-Weiterleitungen auf dem LIVE-Server von ${selected}`,
    new: "Ein frisches, leeres WordPress zum Ausprobieren",
    system: "Alle lokalen Seiten auf einen Blick, dazu Mail, Proxy und Systemcheck",
    orphans: "Lokale Daten von Kunden, die es in mandos nicht mehr gibt",
  };

  // ---- onboarding ------------------------------------------------------------------

  if (needsSetup === null) {
    return <div className="app-loading"><div className="drag-strip" data-tauri-drag-region /><span className="spinner" /></div>;
  }
  if (needsSetup) {
    return <SetupScreen logs={logs} isRunning={isRunning} onRunSetup={(args) => run("setup", null, args)} />;
  }

  const showHead = !(view === "client" || view === "dev") || !selected;
  const backLink = (view === "clone" || view === "redirects") && selected && (
    <button className="btn-ghost back-btn" onClick={() => setView("client")}><Icon name="arrow_back" size={15} />{selected}</button>
  );

  return (
    <div className="app-container">
      {/* No title bar: these strips (and the page header) move the window. */}
      <div className="drag-strip" data-tauri-drag-region />

      <aside className="sidebar">
        <div className="sidebar-drag" data-tauri-drag-region />
        <div className="sidebar-header">
          <div className="app-brand">
            <img className="brand-logo" src="/wpsite-logo-solo.png" alt="wpsite" />
            <h1 className="brand-title">wpsite</h1>
          </div>
        </div>

        <nav className="sidebar-nav">
          <div className="nav-section clients-section">
            <div className="section-header">
              <span>SEITEN</span>
              <button onClick={refreshSites} className="refresh-btn" title="Kunden und Dev-Seiten neu laden">
                <Icon name="refresh" size={19} />
              </button>
            </div>
            <div className="client-well">
              <div className="client-well-scroll">
                <div className="group-heading">Kunden</div>
                <ul className="nav-list">
                  {byCustomer(clients).map((g) => {
                    const item = (c: ClientEntry, sub: string) => siteItem(c.name, false, c.registered ? "" : "unregistered",
                      c.registered ? undefined : "In mandos, aber noch nicht in wpsite – „Server testen“ nimmt ihn auf", sub);
                    const c = g[0];
                    if (g.length === 1) return item(c, otherNames(c.name, [c.customer, c.team_name]));
                    return (
                      <li key={`g:${c.customer_id}`} className="customer-group">
                        <div className="customer-name">{c.customer}{c.customer_team !== c.customer && <span className="nav-sub">{c.customer_team}</span>}</div>
                        <ul className="server-list">{g.map((s) => item(s, otherNames(s.name, [s.team_name])))}</ul>
                      </li>
                    );
                  })}
                  {clients.length === 0 && !error && <li className="empty-state">Keine Kunden – ist Google Drive verbunden?</li>}
                  {error && <li className="error-state" title={error}>Kundenliste konnte nicht geladen werden</li>}
                </ul>
                <div className="group-heading">Dev-Seiten</div>
                <ul className="nav-list">
                  {devSites.map((d) => siteItem(d, true))}
                  {devSites.length === 0 && <li className="empty-state">Noch keine – klone einen Kunden oder leg eine neue an.</li>}
                </ul>
              </div>
            </div>
          </div>

          <div className="nav-section system-section">
            <div className="section-header">SYSTEM</div>
            <ul className="nav-list">
              <li>
                <button className={`nav-item ${view === "new" ? "active" : ""}`} onClick={() => go("new", null)}>
                  <span className="client-icon"><Icon name="add" /></span><span>Neue Dev-Seite</span>
                </button>
              </li>
              <li>
                <button className={`nav-item ${view === "system" ? "active" : ""}`} onClick={() => go("system", null)}>
                  <span className="client-icon"><Icon name="monitor_heart" /></span><span>System &amp; Dienste</span>
                </button>
              </li>
              {visibleOrphans.length > 0 && (
                <li>
                  <button className={`nav-item ${view === "orphans" ? "active" : ""}`} onClick={() => go("orphans", null)}>
                    <span className="client-icon"><Icon name="warning" /></span>
                    <span className="client-name">Verwaiste Daten</span>
                    <span className="nav-count">{visibleOrphans.length}</span>
                  </button>
                </li>
              )}
            </ul>
          </div>
        </nav>
      </aside>

      <main className="main-content">
        <section className="actions-section">
          {update && (
            <div className="update-banner">
              <span>Update {update.version} verfügbar (du hast {update.current})</span>
              <button className="btn-primary" onClick={installUpdate} disabled={updating || isRunning}>
                {updating ? "Wird installiert …" : "Update installieren"}
              </button>
            </div>
          )}

          {showHead && (
            <header className="content-header" data-tauri-drag-region>
              <div className="header-info" data-tauri-drag-region>
                {backLink}
                <h2 className="current-title" data-tauri-drag-region>{headerTitle[view] || "wpsite"}</h2>
                <p className="current-subtitle" data-tauri-drag-region>{headerSubtitle[view]}</p>
              </div>
              <div className="status-indicator">{statusBadge}</div>
            </header>
          )}

          {/* ---- Client page ---- */}
          {view === "client" && selected && (
            <div className="detail">
              <div className="hero" data-tauri-drag-region>
                <div className="hero-top" data-tauri-drag-region>
                  <div className="hero-id" data-tauri-drag-region>
                    {entry && entry.customer && otherNames(selected, [entry.customer]) && (
                      <div className="hero-customer">{entry.customer}{entry.customer_team !== entry.customer && <span className="orig-name">{entry.customer_team}</span>}</div>
                    )}
                    <h2 className="hero-name" data-tauri-drag-region>
                      {selected}
                      {entry?.team_name && entry.team_name !== selected && (
                        <span className="orig-name" title={`Im Team heißt er „${entry.team_name}“ – dieser Name funktioniert überall weiter.`}>{entry.team_name}</span>
                      )}
                      {stateBadge(st)}
                      {unregistered && <span className="state-badge new">noch nicht in wpsite</span>}
                    </h2>
                    <div className="hero-meta">
                      {info?.domain && (
                        <button className="hero-link" title={`https://${info.domain}`} onClick={() => open(`https://${info.domain}`)}>
                          {info.domain}<Icon name="open_in_new" size={13} />
                        </button>
                      )}
                      {st?.url && running && (
                        <button className="hero-link" title={st.url} onClick={() => open(st.url)}>
                          {st.url.replace(/^https?:\/\//, "")}<Icon name="open_in_new" size={13} />
                        </button>
                      )}
                      {backups[0] && <span>Letztes Backup {backupLabel(backups[0])}</span>}
                    </div>
                  </div>
                  <div className="hero-side">
                    {statusBadge}
                    <MoreMenu
                      disabled={isRunning}
                      items={[
                        ...(running ? [{ label: "Datenbank öffnen", icon: "database", onClick: () => doDb(selected) } as MenuItem] : []),
                        { label: "Als Dev-Seite klonen …", icon: "file_copy", onClick: openClone },
                        { label: "Weiterleitungen …", icon: "alt_route", onClick: () => setView("redirects") },
                        { label: "Screenshot-Vergleich öffnen", icon: "compare", separatorBefore: true, onClick: () => doReview(selected) },
                        { label: "Wartungsbericht öffnen", icon: "description", onClick: () => doReport(selected) },
                        ...(built ? [{ label: "Lokale Kopie entfernen …", icon: "delete", danger: true, separatorBefore: true, onClick: () => askDestroy(selected, false) } as MenuItem] : []),
                      ]}
                    />
                  </div>
                </div>
                <div className="hero-actions">
                  {primaryLocal(selected, false)}
                  <ActionButton icon="cloud_upload" label="Backup erstellen" cmd={`wpsite backup ${selected}`} disabled={isRunning} mark={markOf("backup")}
                    tip="Lädt Datenbank und Dateien vom LIVE-Server und legt sie auf diesem Mac und in Google Drive ab. Am LIVE-Server ändert sich nichts."
                    onClick={() => doBackup(selected)} />
                  <ActionButton icon="fact_check" label="Server testen" cmd={`wpsite test ${selected}`} disabled={isRunning} mark={markOf("test")}
                    tip="Prüft nur lesend, ob der LIVE-Server bereit ist: SSH, Programme, Pfade und ob WordPress startet."
                    onClick={() => doTest(selected)} />
                </div>
              </div>

              {unregistered && (
                <div className="detail-card warn-card">
                  <div className="detail-card-title">Noch nicht in wpsite</div>
                  <p className="card-lead">
                    mandos hat einen Zugang für <b>{selected}</b>, wpsite kennt den Kunden aber noch nicht. Ein erfolgreicher
                    „Server testen“ (oder das erste Backup) nimmt ihn auf – danach stehen alle Aktionen zur Verfügung.
                  </p>
                  <div className="detail-actions">
                    <button className="btn-primary with-icon" onClick={() => doTest(selected)} disabled={isRunning}><Icon name="fact_check" size={17} />Server testen</button>
                  </div>
                </div>
              )}

              {/* Quarterly maintenance, as the three steps it is. */}
              <div className="detail-card">
                <div className="detail-card-title">Wartung</div>
                <ol className="steps">
                  {/* Phase 1: a fresh backup, and the local copy built from it. */}
                  <li className="step">
                    <span className="step-no">1</span>
                    <div className="step-body">
                      <div className="step-title">Vorbereiten</div>
                      <p className="step-text">
                        <span className="step-line"><b>Backup:</b> {backups[0] ? backupLabel(backups[0]) : "noch keins auf diesem Mac"}</span>
                        <span className="step-line"><b>Lokale Kopie:</b>{" "}
                          {replica === "none" && (backups[0] ? "noch nicht gebaut" : "braucht erst ein Backup")}
                          {replica === "current" && "auf dem Stand des neuesten Backups"}
                          {replica === "stale" && <>veraltet – gebaut aus dem Backup {backupLabel(builtFrom)}. Neu bauen, damit die Probe den aktuellen LIVE-Stand testet.</>}
                          {replica === "unknown" && "unbekannt, aus welchem Backup sie stammt (vor dieser Version gebaut) – am besten neu bauen"}
                        </span>
                      </p>
                    </div>
                    <div className="step-actions">
                      <ActionButton variant={backups[0] ? "ghost" : "solid"} icon="cloud_upload" label="Backup erstellen" cmd={`wpsite backup ${selected}`}
                        disabled={isRunning} mark={markOf("backup")} tip="Frischer Stand vom LIVE-Server – die Grundlage für Kopie und Probe. Am LIVE-Server ändert sich nichts."
                        onClick={() => doBackup(selected)} />
                      <ActionButton variant={replica === "current" ? "ghost" : "solid"} icon={built ? "restart_alt" : "construction"}
                        label={built ? "Neu bauen" : "Kopie bauen"} cmd={`wpsite build ${selected}`}
                        disabled={isRunning || backups.length === 0} mark={markOf("build")}
                        tip={backups.length === 0 ? "Es gibt noch kein Backup – erst „Backup erstellen“."
                          : built ? "Ersetzt die lokale Kopie durch das neueste Backup. Lokale Änderungen gehen dabei verloren."
                          : "Baut aus dem neuesten Backup eine lokale Kopie unter .test – ein paar Minuten."}
                        onClick={() => doBuild(selected)} />
                    </div>
                  </li>
                  {/* Phase 2: the rehearsal on the local copy + the visual comparison. */}
                  <li className="step">
                    <span className="step-no">2</span>
                    <div className="step-body">
                      <div className="step-title">Update lokal proben</div>
                      <p className="step-text">
                        {!built ? "Braucht eine lokale Kopie – erst Schritt 1."
                          : !running ? "Die lokale Kopie ist gestoppt – erst starten."
                          : replica === "stale" ? "Die lokale Kopie ist veraltet – besser erst neu bauen (Schritt 1)."
                          : "Core, Plugins und Themes auf der lokalen Kopie aktualisieren, dann den Screenshot-Vergleich vorher/nachher ansehen."}
                      </p>
                    </div>
                    <div className="step-actions">
                      {built && !running && (
                        <ActionButton variant="ghost" icon="play_arrow" label="Starten" cmd={`wpsite start ${selected}`} disabled={isRunning} mark={markOf("start")}
                          tip="Startet die gestoppte lokale Kopie." onClick={() => doStart(selected)} />
                      )}
                      <ActionButton variant="solid" icon="upgrade" label="Update proben" cmd={`wpsite upgrade ${selected}`}
                        disabled={isRunning || !running} mark={markOf("upgrade")}
                        tip={running ? "Probt das Update auf der lokalen Kopie. Am LIVE-Server ändert sich nichts." : "Nur mit laufender lokaler Kopie."}
                        onClick={() => doUpgrade(selected)} />
                      <ActionButton variant="ghost" icon="compare" label="Vergleich ansehen" cmd={`wpsite review ${selected}`} disabled={isRunning}
                        tip="Öffnet den Screenshot-Vergleich der letzten Probe im Browser." onClick={() => doReview(selected)} />
                    </div>
                  </li>
                  {/* Phase 3: is LIVE ready (read-only), then the real thing. */}
                  <li className="step">
                    <span className="step-no live">3</span>
                    <div className="step-body">
                      <div className="step-title">Update LIVE</div>
                      <p className="step-text">Erst wenn der Vergleich gut aussieht. „LIVE prüfen“ ist nur lesend und jederzeit sicher; „Update LIVE“ fragt vorher nach.</p>
                    </div>
                    <div className="step-actions">
                      <ActionButton variant="ghost" icon="fact_check" label="LIVE prüfen" cmd={`wpsite apply ${selected} --check`}
                        disabled={isRunning} mark={markOf("apply-check")}
                        tip="Prüft nur lesend, ob der LIVE-Server bereit für das Update ist (Platz, Schreibrechte, Downloads, Seite gesund) und zeigt, was aktualisiert würde."
                        onClick={() => doApplyCheck(selected)} />
                      <ActionButton variant="danger" icon="rocket_launch" label="Update LIVE …" cmd={`wpsite apply ${selected}`}
                        disabled={isRunning} mark={markOf("apply")}
                        tip="Führt das geprobte Update auf dem LIVE-Server aus – mit Sicherung, Wartungsmodus und Abschluss-Check. Fragt vorher nach."
                        onClick={() => askApply(selected)} />
                    </div>
                  </li>
                </ol>
              </div>

              <div className="card-row">
                <div className="detail-card">
                  <div className="detail-card-title">Lokale Kopie</div>
                  <div className="facts-wrap">
                    <div className="fact-list">
                      <Fact label="Zustand" value={!built ? "nicht gebaut" : running ? "läuft" : "gestoppt"} copy={false} mono={false} />
                      <Fact label="Adresse" value={st?.url} empty="—" open={running && st ? () => open(st.url) : undefined} />
                      <Fact label="Gebaut aus Backup" value={built ? (builtFrom ? backupLabel(builtFrom) : "unbekannt") : ""} copy={false} mono={false} />
                      <Fact label="Backend-Login" value={built ? "wpsite / wpsite" : ""} copy={false} />
                      <Fact label="Backups" value={backups.length ? `${backups.length} auf diesem Mac` : ""} empty="keine" copy={false} mono={false} />
                    </div>
                  </div>
                  <div className="detail-actions wrap">
                    {built && (
                      <ActionButton variant="ghost" icon="restart_alt" label="Neu bauen" cmd={`wpsite build ${selected}`} disabled={isRunning || backups.length === 0}
                        mark={markOf("build")} tip="Ersetzt die lokale Kopie durch das neueste Backup. Lokale Änderungen gehen dabei verloren."
                        onClick={() => doBuild(selected)} />
                    )}
                    {running && (
                      <ActionButton variant="ghost" icon="stop" label="Stoppen" cmd={`wpsite stop ${selected}`} disabled={isRunning} mark={markOf("stop")}
                        tip="Hält die lokale Kopie an. Alle Daten bleiben erhalten." onClick={() => doStop(selected)} />
                    )}
                    {running && (
                      <ActionButton variant="ghost" icon="database" label="Datenbank" cmd={`wpsite db ${selected}`} disabled={isRunning} mark={markOf("db")}
                        tip="Öffnet die Datenbank im Browser (Adminer, bereits angemeldet)." onClick={() => doDb(selected)} />
                    )}
                    {!built && primaryLocal(selected, false)}
                  </div>
                </div>

                <div className="detail-card">
                  <div className="detail-card-title">LIVE-Server</div>
                  <div className="facts-wrap">
                    <div className="fact-list">
                      <Fact label="Domain" value={info?.domain} open={info?.domain ? () => open(`https://${info.domain}`) : undefined} />
                      <Fact label="SSH-Ziel" value={info?.ssh} empty="kein Zugang in mandos" />
                    </div>
                  </div>
                  <div className="detail-actions wrap">
                    <ActionButton variant="ghost" icon="alt_route" label="Weiterleitungen" disabled={isRunning}
                      tip="Weiterleitungen in der .htaccess des LIVE-Servers ansehen und ändern." cmd={`wpsite redirect list ${selected}`}
                      onClick={() => setView("redirects")} />
                    <ActionButton variant="ghost" icon="file_copy" label="Als Dev-Seite klonen" disabled={isRunning}
                      tip="Baut aus einem Backup eine eigene Dev-Seite zum Ausprobieren." cmd={`wpsite clone ${selected} <name>`}
                      onClick={openClone} />
                  </div>
                </div>
              </div>
            </div>
          )}

          {/* ---- Dev site page ---- */}
          {view === "dev" && selected && (
            <div className="detail">
              <div className="hero" data-tauri-drag-region>
                <div className="hero-top" data-tauri-drag-region>
                  <div className="hero-id" data-tauri-drag-region>
                    <h2 className="hero-name" data-tauri-drag-region>
                      {selected}
                      <span className="state-badge dev">Dev-Seite</span>
                      {stateBadge(st)}
                    </h2>
                    <div className="hero-meta">
                      {st?.url && (
                        running
                          ? <button className="hero-link" title={st.url} onClick={() => open(st.url)}>{st.url.replace(/^https?:\/\//, "")}<Icon name="open_in_new" size={13} /></button>
                          : <span>{st.url.replace(/^https?:\/\//, "")}</span>
                      )}
                    </div>
                  </div>
                  <div className="hero-side">
                    {statusBadge}
                    <MoreMenu disabled={isRunning} items={[
                      { label: "Dev-Seite entfernen …", icon: "delete", danger: true, onClick: () => askDestroy(selected, true) },
                    ]} />
                  </div>
                </div>
                <div className="hero-actions">
                  {built ? primaryLocal(selected, true) : (
                    <span className="hero-note">Diese Dev-Seite hat keinen Container mehr – entferne sie und leg sie neu an.</span>
                  )}
                  {running && (
                    <ActionButton icon="stop" label="Stoppen" cmd={`wpsite stop ${selected}`} disabled={isRunning} mark={markOf("stop")}
                      tip="Hält die Dev-Seite an. Alle Daten bleiben erhalten." onClick={() => doStop(selected)} />
                  )}
                  {running && (
                    <ActionButton icon="database" label="Datenbank" cmd={`wpsite db ${selected}`} disabled={isRunning} mark={markOf("db")}
                      tip="Öffnet die Datenbank im Browser (Adminer, bereits angemeldet)." onClick={() => doDb(selected)} />
                  )}
                </div>
              </div>

              <div className="card-row">
                <div className="detail-card">
                  <div className="detail-card-title">Dev-Seite</div>
                  <div className="facts-wrap">
                    <div className="fact-list">
                      <Fact label="Zustand" value={!built ? "nicht gebaut" : running ? "läuft" : "gestoppt"} copy={false} mono={false} />
                      <Fact label="Adresse" value={st?.url} open={running && st ? () => open(st.url) : undefined} />
                      <Fact label="Backend" value={st?.admin_url} open={st?.admin_url ? () => open(st.admin_url) : undefined} />
                      <Fact label="Backend-Login" value="wpsite / wpsite" copy={false} />
                    </div>
                  </div>
                </div>

                <div className="detail-card">
                  <div className="detail-card-title">Plugin live einbinden</div>
                  <p className="card-lead">Bindet einen Plugin-Ordner von diesem Mac direkt in die Seite ein – jede Änderung ist sofort sichtbar.</p>
                  <div className="field-grid narrow">
                    <label className="field-row">
                      <span className="field-label">Ordner</span>
                      <input className="field-input" type="text" placeholder="~/git/aule (Standard)" value={injFrom} onChange={(e) => setInjFrom(e.target.value)} {...noAutofix} />
                      <span className="field-hint">Absoluter Pfad. Leer = ~/git/aule.</span>
                    </label>
                    <label className="field-row">
                      <span className="field-label">Plugin-Name (Slug)</span>
                      <input className="field-input" type="text" placeholder="aule (Standard)" value={injSlug} onChange={(e) => setInjSlug(e.target.value)} {...noAutofix} />
                      <span className="field-hint">Ein vorhandenes Plugin gleichen Namens wird als „…-alt“ beiseitegelegt.</span>
                    </label>
                  </div>
                  <label className="checkbox-row">
                    <input type="checkbox" checked={injActivate} onChange={(e) => setInjActivate(e.target.checked)} />
                    <span>Plugin danach aktivieren</span>
                  </label>
                  <div className="detail-actions">
                    <ActionButton variant="solid" icon="extension" label="Einbinden" cmd={`wpsite inject ${selected}`} disabled={isRunning || !built} mark={markOf("inject")}
                      tip={built ? "Startet die Seite mit dem eingebundenen Ordner neu." : "Nur mit gebauter Dev-Seite."} onClick={submitInject} />
                  </div>
                </div>
              </div>
            </div>
          )}

          {/* ---- Clone (from an on-disk backup only — clone never takes a fresh backup) ---- */}
          {view === "clone" && selected && (
            <div className="detail">
              <div className="detail-card">
                <div className="detail-card-title">Neue Dev-Seite aus {selected}</div>
                {backups.length === 0 && info ? (
                  <>
                    <p className="card-lead">Für {selected} liegt noch kein Backup auf diesem Mac. Geklont wird immer aus einem vorhandenen Backup.</p>
                    <div className="detail-actions">
                      <button className="btn-primary with-icon" onClick={() => doBackup(selected)} disabled={isRunning}><Icon name="cloud_upload" size={17} />Backup erstellen</button>
                    </div>
                  </>
                ) : (
                  <>
                    <div className="field-grid">
                      <label className="field-row">
                        <span className="field-label">Name der Dev-Seite<em className="req">*</em></span>
                        <input className="field-input" type="text" value={cloneName} placeholder="z. B. acme-dev" onChange={(e) => setCloneName(e.target.value)} autoFocus {...noAutofix} />
                        {nameProblem(cloneName)
                          ? <span className="field-hint error">{nameProblem(cloneName)}</span>
                          : <span className="field-hint">Kleinbuchstaben, Ziffern und Bindestriche – wird zur Adresse der Dev-Seite.</span>}
                      </label>
                      <label className="field-row">
                        <span className="field-label">Backup</span>
                        <select className="field-input field-select" value={cloneBackup} onChange={(e) => setCloneBackup(e.target.value)} disabled={!info}>
                          {backups.map((b, i) => <option key={b} value={i === 0 ? "" : b}>{backupLabel(b)}{i === 0 ? " – neuestes" : ""}</option>)}
                        </select>
                        <span className="field-hint">Funktioniert auch offline. Echte Medien oder Platzhalter – wie im Backup.</span>
                      </label>
                    </div>
                    <div className="detail-actions">
                      <button className="btn-primary with-icon" onClick={submitClone} disabled={isRunning || !cloneName || !!nameProblem(cloneName) || !info}>
                        <Icon name="file_copy" size={17} />Dev-Seite anlegen
                      </button>
                      <button className="btn-cancel" onClick={() => setView("client")}>Abbrechen</button>
                    </div>
                  </>
                )}
              </div>
            </div>
          )}

          {view === "redirects" && selected && <RedirectsView client={selected} isRunning={isRunning} run={(c, t, e) => run(c, t, e, { mark: "redirect" })} />}

          {/* ---- New dev site ---- */}
          {view === "new" && (
            <div className="detail">
              <div className="detail-card">
                <div className="detail-card-title">Dev-Seite anlegen</div>
                <div className="field-grid">
                  <label className="field-row">
                    <span className="field-label">Name<em className="req">*</em></span>
                    <input className="field-input" type="text" value={newName} placeholder="z. B. plugin-test" onChange={(e) => setNewName(e.target.value)} autoFocus {...noAutofix}
                      onKeyDown={(e) => { if (e.key === "Enter") submitNew(); }} />
                    {nameProblem(newName)
                      ? <span className="field-hint error">{nameProblem(newName)}</span>
                      : <span className="field-hint">Kleinbuchstaben, Ziffern und Bindestriche – wird zur Adresse der Seite.</span>}
                  </label>
                  <label className="field-row">
                    <span className="field-label">PHP-Version</span>
                    <select className="field-input field-select" value={newPhp} onChange={(e) => setNewPhp(e.target.value)}>
                      {NEW_PHP.map((v, i) => <option key={v} value={v}>PHP {v}{i === 0 ? " (Standard)" : ""}</option>)}
                    </select>
                    <span className="field-hint">Immer der neueste Patch dieser Version.</span>
                  </label>
                </div>
                <p className="field-hint">Frisches WordPress ohne Beispielinhalte. Login im Backend: wpsite / wpsite</p>
                <div className="detail-actions">
                  <button className="btn-primary with-icon" onClick={submitNew} disabled={isRunning || !newName || !!nameProblem(newName)}>
                    <Icon name="add" size={17} />Dev-Seite anlegen
                  </button>
                </div>
              </div>
            </div>
          )}

          {/* ---- System & services ---- */}
          {view === "system" && (
            <div className="detail">
              <div className="detail-card">
                <div className="card-head">
                  <div className="detail-card-title">Lokale Seiten</div>
                  <button className="btn-ghost" onClick={() => run("stop --all", null)} disabled={isRunning || !siteStatuses.some((s) => s.state === "running")}>
                    <Icon name="stop_circle" size={15} />Alle stoppen
                  </button>
                </div>
                {siteStatuses.length === 0 ? (
                  <div className="table-empty">Noch keine lokale Seite gebaut.</div>
                ) : (
                  <div className="table-scroll">
                    <table className="data-table selectable">
                      <thead><tr><th>Seite</th><th>Zustand</th><th>Adresse</th><th></th></tr></thead>
                      <tbody>
                        {siteStatuses.map((s) => {
                          const dev = devSites.includes(s.name) && !clientNames.includes(s.name);
                          return (
                            <tr key={s.name} onClick={() => (dev ? selectDev(s.name) : selectClient(s.name))}>
                              <td><span className="cell-site"><Icon name={dev ? "science" : "folder"} size={16} />{s.name}</span></td>
                              <td>{stateBadge(s)}</td>
                              <td className="mono muted">{s.url.replace(/^https?:\/\//, "")}</td>
                              <td className="row-action">
                                {s.state === "running" && (
                                  <button className="btn-ghost" onClick={(e) => { e.stopPropagation(); openAdmin(s.name); }}><Icon name="dashboard" size={15} />Backend</button>
                                )}
                              </td>
                            </tr>
                          );
                        })}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>

              <div className="service-grid">
                <div className="detail-card service">
                  <div className="service-head"><Icon name="mail" size={22} /><div className="detail-card-title">Mail-Postfach</div></div>
                  <p className="card-lead">Alle Mails der lokalen Seiten landen hier – nichts geht an echte Empfänger.</p>
                  <div className="detail-actions wrap">
                    <button className="btn-primary with-icon" onClick={() => open("http://localhost:8025")}><Icon name="inbox" size={17} />Postfach öffnen</button>
                    <button className="btn-cancel" onClick={() => run("mail status", null)} disabled={isRunning}>Status</button>
                  </div>
                </div>
                <div className="detail-card service">
                  <div className="service-head"><Icon name="dns" size={22} /><div className="detail-card-title">Proxy &amp; .test-Adressen</div></div>
                  <p className="card-lead">Der gemeinsame Proxy, über den alle lokalen Seiten unter .test erreichbar sind.</p>
                  <div className="detail-actions wrap">
                    <button className="btn-primary with-icon" onClick={() => run("proxy status", null)} disabled={isRunning}><Icon name="fact_check" size={17} />Proxy prüfen</button>
                  </div>
                </div>
                <div className="detail-card service">
                  <div className="service-head"><Icon name="monitor_heart" size={22} /><div className="detail-card-title">Systemcheck</div></div>
                  <p className="card-lead">Prüft Programme, Docker, die Kundenlisten und ob Google Drive erreichbar ist.</p>
                  <div className="detail-actions wrap">
                    <button className="btn-primary with-icon" onClick={() => run("doctor", null)} disabled={isRunning}><Icon name="fact_check" size={17} />Systemcheck starten</button>
                    <button className="btn-cancel" onClick={() => run("prefetch", null)} disabled={isRunning} title="WordPress-Images und WP-CLI für den Offline-Betrieb laden">Offline-Vorrat laden</button>
                  </div>
                </div>
              </div>
            </div>
          )}

          {/* ---- Orphans ---- */}
          {view === "orphans" && (
            <div className="detail">
              {visibleOrphans.length === 0 && <div className="detail-card"><p className="card-lead">Nichts mehr zu tun.</p></div>}
              {visibleOrphans.map((o) => (
                <div className="detail-card warn-card" key={o.id}>
                  <div className="detail-card-title">{o.name}</div>
                  <p className="card-lead">
                    Auf diesem Mac liegen noch Daten (Backups, lokale Kopie) von <b>{o.name}</b>, aber mandos kennt diesen Kunden
                    nicht mehr. Google Drive bleibt in jedem Fall unberührt.
                  </p>
                  <div className="detail-actions wrap">
                    <button className="btn-primary with-icon" onClick={() => run("orphans", null, ["--archive", o.id])} disabled={isRunning}><Icon name="archive" size={17} />Archivieren</button>
                    <button className="btn-cancel" onClick={() => setKeptOrphans([...keptOrphans, o.id])} disabled={isRunning}>Vorerst behalten</button>
                    <button className="btn-danger-ghost with-icon" disabled={isRunning} onClick={() => ask({
                      title: "Lokale Daten löschen",
                      lead: <>Alle lokalen Daten von <strong>{o.name}</strong> werden endgültig gelöscht – auch die Backups auf diesem Mac.</>,
                      note: "Google Drive bleibt unberührt.",
                      word: o.name, button: "Endgültig löschen", run: () => run("orphans", null, ["--delete", o.id, "--yes"]),
                    })}><Icon name="delete" size={17} />Löschen …</button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </section>

        <ResultBar result={result} running={isRunning} logs={logs} tab={tab} onTab={setTab} onDismiss={() => setResult(null)} onClear={() => setLogs("")} />
      </main>

      {/* Type-the-name confirmation */}
      {confirm && (
        <div className="modal-backdrop" onClick={() => setConfirm(null)}>
          <div className="confirm-overlay" onClick={(e) => e.stopPropagation()}>
            <div className="confirm-card">
              <h3><Icon name="warning" size={20} />{confirm.title}</h3>
              <p>{confirm.lead}</p>
              <p className="confirm-desc">{confirm.note}</p>
              <div className="confirm-form">
                <label htmlFor="confirm-input">Zum Bestätigen bitte <strong>{confirm.word}</strong> eingeben:</label>
                <input id="confirm-input" type="text" value={confirmInput} onChange={(e) => setConfirmInput(e.target.value)} placeholder={confirm.word} autoFocus {...noAutofix}
                  onKeyDown={(e) => { if (e.key === "Enter" && confirmInput === confirm.word) { const c = confirm; setConfirm(null); c.run(); } }} />
                <div className="confirm-buttons">
                  <button className="btn-cancel" onClick={() => setConfirm(null)}>Abbrechen</button>
                  <button className="btn-danger" disabled={confirmInput !== confirm.word} onClick={() => { const c = confirm; setConfirm(null); c.run(); }}>
                    {confirm.button}
                  </button>
                </div>
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}

export default App;
