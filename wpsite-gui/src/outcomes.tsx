import { Outcome, NextStep } from "./ResultBar";

// Turning a finished wpsite command (exit code + its output) into a result card in plain
// German. The checks follow wpsite's own messages (common.sh `die`/`log_*`: "✗ …" errors,
// "! …" warnings). If a case isn't recognised, the card still says success or failure
// honestly and points at the Terminal tab for the details — never guess.

export interface RunResult {
  code: number | null;
  output: string;
}

const lines = (out: string) => out.split("\n").map((l) => l.trim()).filter(Boolean);

// The most telling line for an error: wpsite's last "✗" message, else the last real line.
export function reason(out: string): string {
  const ls = lines(out).filter((l) => !l.startsWith("$ ") && !l.startsWith("Befehl "));
  const m = [...ls].reverse().find((l) => l.startsWith("✗ "));
  return (m || ls[ls.length - 1] || "").replace(/^✗ /, "");
}

// wpsite's "!" warnings (success, but worth reading). Indented detail lines are skipped.
const warnings = (out: string) =>
  [...new Set(out.split("\n").filter((l) => l.startsWith("! ")).map((l) => l.slice(2).trim()).filter(Boolean))];

const Code = ({ children }: { children: string }) => <code className="res-code">{children}</code>;
const TERM_HINT = "Die vollständige Ausgabe steht im Terminal.";

// ---- plain-words labels per command -------------------------------------------------

export interface Spec {
  context: string;
  running: string;
  runningText?: string;
  ok: string;
  okText?: string;
  err: string;
}

export function describe(cmd: string, target: string | null, extra: string[] = []): Spec {
  const t = target || "";
  const ctx = (label: string) => (t ? `${label} · ${t}` : label);
  switch (cmd) {
    case "build":
      return { context: ctx("Lokale Kopie bauen"), running: "Die lokale Kopie wird gebaut …",
        runningText: "Backup entpacken, Datenbank importieren, Adressen umschreiben – das dauert ein paar Minuten.",
        ok: "Die lokale Kopie läuft", okText: "Login im Backend: wpsite / wpsite", err: "Die lokale Kopie konnte nicht gebaut werden" };
    case "backup":
      return { context: ctx("Backup"), running: "Backup wird erstellt …",
        runningText: "Datenbank und Dateien werden vom LIVE-Server geladen – je nach Seite einige Minuten.",
        ok: "Das Backup ist fertig", okText: "Es liegt auf diesem Mac und – wenn Google Drive verbunden ist – im Projektordner.",
        err: "Das Backup ist fehlgeschlagen" };
    case "clone":
      return { context: ctx("Als Dev-Seite klonen"), running: `Dev-Seite „${extra[0] || ""}“ wird gebaut …`,
        runningText: "Aus dem gewählten Backup – ohne Verbindung zum LIVE-Server.",
        ok: `Die Dev-Seite „${extra[0] || ""}“ läuft`, okText: "Login im Backend: wpsite / wpsite", err: "Die Dev-Seite konnte nicht angelegt werden" };
    case "start":
      return { context: ctx("Starten"), running: "Wird gestartet …", ok: "Die Seite läuft wieder", err: "Die Seite konnte nicht gestartet werden" };
    case "stop":
      return { context: ctx("Stoppen"), running: "Wird gestoppt …", ok: "Die Seite ist gestoppt", okText: "Alle Daten bleiben erhalten – „Starten“ holt sie zurück.", err: "Die Seite konnte nicht gestoppt werden" };
    case "stop --all":
      return { context: "Alle stoppen", running: "Alle lokalen Seiten werden gestoppt …", ok: "Alle lokalen Seiten sind gestoppt", okText: "Alle Daten bleiben erhalten.", err: "Nicht alle Seiten konnten gestoppt werden" };
    case "db":
      return { context: ctx("Datenbank"), running: "Datenbank wird geöffnet …", ok: "Die Datenbank ist im Browser geöffnet", okText: "Adminer, bereits angemeldet.", err: "Die Datenbank konnte nicht geöffnet werden" };
    case "test":
      return { context: ctx("Server testen"), running: "Der LIVE-Server wird geprüft …",
        runningText: "Nur lesend – SSH, Programme, Pfade und ob WordPress startet.",
        ok: "Der LIVE-Server ist bereit", okText: "Backups und Updates können laufen.", err: "Der LIVE-Server ist nicht bereit" };
    case "upgrade":
      return { context: ctx("Update proben"), running: "Das Update wird auf der lokalen Kopie geprobt …",
        runningText: "Core, Plugins und Themes werden aktualisiert, vorher/nachher mit Screenshots.",
        ok: "Das Update ist lokal geprobt", okText: "Sieh dir den Vergleich an – sieht alles gut aus, kann das Update LIVE gehen.",
        err: "Bei der Probe gab es Probleme" };
    case "apply":
      if (extra.includes("--check")) {
        return { context: ctx("LIVE prüfen"), running: "Der LIVE-Server wird vorab geprüft …",
          runningText: "Nur lesend – es wird nichts verändert.",
          ok: "Der LIVE-Server ist bereit für das Update", err: "Der LIVE-Server ist noch nicht bereit für das Update" };
      }
      return { context: ctx("Update LIVE"), running: "Das Update läuft auf dem LIVE-Server …",
        runningText: "Sicherung, Wartungsmodus, Updates, Abschluss-Check – bitte nicht unterbrechen.",
        ok: "Das Update ist LIVE", okText: "Abschluss-Check bestanden, Test-Mail verschickt.", err: "Das Update LIVE ist nicht sauber abgeschlossen" };
    case "destroy":
      return { context: ctx("Entfernen"), running: "Wird entfernt …", ok: "Die lokale Seite ist entfernt", okText: "Backups bleiben erhalten.", err: "Die Seite konnte nicht entfernt werden" };
    case "new":
      return { context: `Neue Dev-Seite · ${extra[0] || ""}`, running: `„${extra[0] || ""}“ wird angelegt …`,
        runningText: "Frisches WordPress ohne Beispielinhalte.",
        ok: `Die Dev-Seite „${extra[0] || ""}“ läuft`, okText: "Login im Backend: wpsite / wpsite", err: "Die Dev-Seite konnte nicht angelegt werden" };
    case "inject":
      return { context: ctx("Plugin einbinden"), running: "Plugin wird eingebunden …", ok: "Das Plugin ist live eingebunden", okText: "Änderungen im Plugin-Ordner sind sofort auf der Seite sichtbar.", err: "Das Plugin konnte nicht eingebunden werden" };
    case "doctor":
      return { context: "Systemcheck", running: "System wird geprüft …", ok: "Der Systemcheck ist bestanden", err: "Der Systemcheck hat Probleme gefunden" };
    case "proxy status":
      return { context: "Proxy", running: "Proxy wird geprüft …", ok: "Der Proxy läuft", err: "Mit dem Proxy stimmt etwas nicht" };
    case "mail status":
      return { context: "Mail", running: "Mailpit wird geprüft …", ok: "Mailpit läuft", okText: "Alle Mails der lokalen Seiten landen im Postfach unter localhost:8025.", err: "Mit Mailpit stimmt etwas nicht" };
    case "prefetch":
      return { context: "Offline-Vorrat", running: "Images und WP-CLI werden geladen …", ok: "Alles für den Offline-Betrieb ist da", err: "Nicht alles konnte geladen werden" };
    case "review":
      return { context: ctx("Vergleich"), running: "Vergleich wird geöffnet …", ok: "Der Vergleich ist im Browser geöffnet", err: "Es gibt noch keinen Vergleich" };
    case "report":
      return { context: ctx("Wartungsbericht"), running: "Bericht wird geöffnet …", ok: "Der Wartungsbericht ist geöffnet", err: "Es gibt noch keinen Wartungsbericht" };
    case "maintenance":
      return { context: ctx("Wartungsmodus"), running: "Wartungsmodus wird geprüft …", ok: "Wartungsmodus geprüft", err: "Der Wartungsmodus ist noch aktiv oder nicht prüfbar" };
    case "redirect add":
      return { context: ctx("Weiterleitungen"), running: "Weiterleitung wird eingetragen …", ok: "Die Weiterleitung ist aktiv", okText: "Die .htaccess wurde gesichert und die Startseite geprüft.", err: "Die Weiterleitung wurde nicht eingetragen" };
    case "redirect remove":
      return { context: ctx("Weiterleitungen"), running: "Weiterleitung wird entfernt …", ok: "Die Weiterleitung ist entfernt", err: "Die Weiterleitung wurde nicht entfernt" };
    case "redirect import":
      return { context: ctx("Weiterleitungen"), running: "CSV wird importiert …", ok: "Die Weiterleitungen aus der CSV sind aktiv", err: "Der CSV-Import ist fehlgeschlagen" };
    case "redirect migrate":
      return { context: ctx("Weiterleitungen"), running: "Weiterleitungen werden aus dem Plugin übernommen …", ok: "Die Weiterleitungen aus dem Plugin sind übernommen", err: "Die Übernahme aus dem Plugin ist fehlgeschlagen" };
    case "orphans":
      return extra.includes("--delete")
        ? { context: "Verwaiste Daten", running: "Lokale Daten werden gelöscht …", ok: "Die lokalen Daten sind gelöscht", err: "Die Daten konnten nicht gelöscht werden" }
        : { context: "Verwaiste Daten", running: "Wird archiviert …", ok: "Die lokalen Daten sind archiviert", err: "Die Daten konnten nicht archiviert werden" };
    case "setup":
      return { context: "Einrichtung", running: "Dieser Mac wird eingerichtet …", ok: "Die Einrichtung ist abgeschlossen", err: "Die Einrichtung ist fehlgeschlagen" };
    default:
      return { context: ctx(`wpsite ${cmd}`), running: `wpsite ${cmd} läuft …`, ok: "Der Befehl war erfolgreich", err: "Der Befehl ist fehlgeschlagen" };
  }
}

export function runningOutcome(spec: Spec): Outcome {
  return { status: "run", context: spec.context, title: spec.running, text: spec.runningText };
}

// Actions a result card can offer; the app wires them to the current site.
export interface Acts {
  terminal: () => void;
  retry?: () => void;
  test?: () => void;
}

// Known failure causes that need the same plain explanation whatever the command was.
function knownError(spec: Spec, why: string, out: string, act: Acts): Outcome | null {
  const term: NextStep = { label: "Terminal ansehen", icon: "terminal", ghost: true, onClick: act.terminal };
  if (/is not in wpsite yet/.test(why)) {
    return { status: "err", context: spec.context, title: "Dieser Kunde ist noch nicht in wpsite",
      text: "Ein erfolgreicher „Server testen“ (oder das erste Backup) nimmt ihn auf. Danach klappt diese Aktion.",
      next: act.test ? [{ label: "Server testen", icon: "fact_check", onClick: act.test }] : [] };
  }
  if (/No production access|mandos is not installed|not a WordPress client/.test(why)) {
    return { status: "err", context: spec.context, title: "Kein Zugang zum LIVE-Server",
      text: <>mandos hat für diesen Kunden keinen SSH-Zugang (oder er ist keine WordPress-Seite). Zugänge pflegst du in mandos. wpsite meldet: <Code>{why}</Code></>,
      next: [term] };
  }
  if (/docker daemon not reachable|Cannot connect to the Docker daemon|Is the docker daemon running/i.test(out)) {
    return { status: "err", context: spec.context, title: "Docker läuft nicht",
      text: "Die lokalen Seiten brauchen Docker Desktop. Starte Docker Desktop, warte bis es bereit ist, und versuch es noch einmal.",
      next: act.retry ? [{ label: "Erneut versuchen", icon: "refresh", onClick: act.retry }] : [] };
  }
  if (/registry is not reachable|is Google Drive mounted/.test(why)) {
    return { status: "err", context: spec.context, title: "Google Drive ist nicht erreichbar",
      text: "Die Kundenliste liegt in Google Drive. Starte Google Drive auf diesem Mac und versuch es noch einmal.",
      next: act.retry ? [{ label: "Erneut versuchen", icon: "refresh", onClick: act.retry }] : [] };
  }
  if (/Permission denied \(publickey|Connection timed out|Could not resolve hostname|Connection refused|No route to host/i.test(out)) {
    return { status: "err", context: spec.context, title: "Der LIVE-Server ist nicht erreichbar",
      text: "Die SSH-Verbindung klappt nicht. Prüf Internet und VPN – und in mandos, ob dein Schlüssel auf dem Server installiert ist.",
      next: [...(act.retry ? [{ label: "Erneut versuchen", icon: "refresh" as const, onClick: act.retry }] : []), term] };
  }
  return null;
}

// The default judgement: exit 0 = success (with a hint when wpsite warned), otherwise
// failure with wpsite's own reason. `next` is added on success / failure respectively.
export function judge(spec: Spec, r: RunResult, act: Acts, extra?: { ok?: NextStep[]; err?: NextStep[] }): Outcome {
  const term: NextStep = { label: "Terminal ansehen", icon: "terminal", ghost: true, onClick: act.terminal };
  if (r.code === 0) {
    const w = warnings(r.output);
    if (w.length) {
      return { status: "warn", context: spec.context, title: spec.ok,
        text: <>{w.slice(0, 2).join(" · ")}{w.length > 2 ? ` (+${w.length - 2} weitere Hinweise im Terminal)` : ""}</>,
        next: [...(extra?.ok || []), term] };
    }
    return { status: "ok", context: spec.context, title: spec.ok, text: spec.okText, next: extra?.ok };
  }
  const why = reason(r.output);
  const known = knownError(spec, why, r.output, act);
  if (known) return known;
  return { status: "err", context: spec.context, title: spec.err,
    text: why ? <>wpsite meldet: <Code>{why}</Code></> : TERM_HINT,
    next: [...(extra?.err || []), ...(act.retry ? [{ label: "Erneut versuchen", icon: "refresh" as const, ghost: true, onClick: act.retry }] : []), term] };
}

// apply's own judgement: a non-zero exit can still mean "live, but a page or the test
// mail failed" — the final check in the output says which. Never claim more than it says.
export function applyOutcome(spec: Spec, r: RunResult, act: Acts & { report: () => void; maintenance: () => void }): Outcome {
  if (r.code === 0) {
    return judge(spec, r, act, { ok: [{ label: "Wartungsbericht öffnen", icon: "description", onClick: act.report }] });
  }
  const out = r.output;
  const why = reason(out);
  const known = knownError(spec, why, out, act);
  if (known) return known;
  const term: NextStep = { label: "Terminal ansehen", icon: "terminal", onClick: act.terminal };
  if (/Not applying|fix the preflight failures/.test(out)) {
    return { status: "err", context: spec.context, title: "Nicht gestartet: Die Vorab-Prüfung hat Probleme gefunden",
      text: "Am LIVE-Server wurde nichts verändert. Welche Prüfung fehlschlug, steht im Terminal.", next: [term] };
  }
  if (/PARTLY LIVE/.test(out)) {
    return { status: "err", context: spec.context, title: "Nur teilweise live: Einzelne Seiten des Netzwerks sind im Wartungsmodus",
      text: "Die übrigen Seiten sind erreichbar. Welche Seiten hinter der Wartungsseite bleiben, steht im Abschluss-Check im Terminal.",
      next: [term, { label: "Wartungsmodus prüfen", icon: "construction", ghost: true, onClick: act.maintenance }] };
  }
  if (/KEPT ON|STILL ON/.test(out)) {
    return { status: "err", context: spec.context, title: "Die Seite ist noch im Wartungsmodus",
      text: "WordPress startet nicht sauber oder die Startseite ist kaputt – deshalb sehen Besucher weiter die Wartungsseite. Bitte jetzt prüfen; der Abschluss-Check im Terminal sagt, was fehlt.",
      next: [term, { label: "Wartungsmodus prüfen", icon: "construction", ghost: true, onClick: act.maintenance }] };
  }
  return { status: "warn", context: spec.context, title: spec.err,
    text: <>Der Abschluss-Check im Terminal zeigt, ob die Seite live ist und was nicht geklappt hat{why ? <> – zuletzt: <Code>{why}</Code></> : null}.</>,
    next: [term, { label: "Wartungsbericht öffnen", icon: "description", ghost: true, onClick: act.report }] };
}
