import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import Icon from "./Icon";
import { RunResult } from "./outcomes";

// One wpsite-managed .htaccess redirect (from `wpsite redirect list --porcelain`).
interface RedirectRule {
  source: string;
  target: string;
  code: string;
  regex: boolean;
}

// The production redirects of one client, as a page (no modal): the live rule table with
// a remove button per row, an add row, and the bulk imports. Every write goes through the
// CLI with --yes (no TTY here — its [y/N] would abort) and relies on its own
// backup / verify / rollback; the list is re-read from the server after each run.
export default function RedirectsView({ client, isRunning, run }: {
  client: string;
  isRunning: boolean;
  run: (cmd: string, target: string, extra: string[]) => Promise<RunResult | null>;
}) {
  const [rules, setRules] = useState<RedirectRule[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [source, setSource] = useState("");
  const [target, setTarget] = useState("");
  const [code, setCode] = useState("301");
  const [replace, setReplace] = useState(false);
  const [deactivate, setDeactivate] = useState(false);

  // Reads the LIVE .htaccess over SSH (a few seconds). On failure the page stays usable.
  const reload = async () => {
    setLoading(true);
    setError(null);
    try {
      setRules(await invoke<RedirectRule[]>("get_redirects", { client }));
    } catch (err: any) {
      setRules([]);
      setError(err?.toString() || "Die Weiterleitungen konnten nicht gelesen werden.");
    } finally {
      setLoading(false);
    }
  };
  useEffect(() => { reload(); }, [client]);

  const write = async (sub: string, extra: string[]) => {
    if (isRunning) return;
    const r = await run(`redirect ${sub}`, client, [...extra, "--yes"]);
    if (r) reload();
  };

  const addReady = source.trim() !== "" && target.trim() !== "";
  const add = async () => {
    if (!addReady) return;
    const s = source.trim(), t = target.trim();
    setSource("");
    setTarget("");
    await write("add", [s, t, "--code", code]);
  };
  const bulkFlags = () => [...(replace ? ["--replace"] : []), ...(deactivate ? ["--deactivate-plugin"] : [])];
  const importCsv = async () => {
    const picked = await openDialog({ multiple: false, directory: false, filters: [{ name: "CSV", extensions: ["csv"] }] });
    if (typeof picked !== "string") return; // cancelled
    await write("import", [picked, ...bulkFlags()]);
  };

  const noAutofix = { autoCorrect: "off", autoCapitalize: "off", autoComplete: "off", spellCheck: false } as const;

  return (
    <div className="detail">
      <div className="detail-card">
        <div className="card-head">
          <div className="detail-card-title">Aktive Weiterleitungen</div>
          <button className="btn-ghost" onClick={reload} disabled={loading || isRunning}><Icon name="refresh" size={15} />Neu laden</button>
        </div>
        <p className="card-lead">
          Der von wpsite betreute Block in der <b>.htaccess auf dem LIVE-Server</b>. Vor jeder Änderung wird die Datei
          gesichert; danach wird die Startseite geprüft und bei einem Fehler automatisch zurückgerollt.
        </p>
        {loading ? (
          <div className="table-empty"><span className="spinner" />Weiterleitungen werden vom Server gelesen …</div>
        ) : error ? (
          <div className="table-empty error">{error}</div>
        ) : rules.length === 0 ? (
          <div className="table-empty">Noch keine von wpsite verwalteten Weiterleitungen.</div>
        ) : (
          <div className="table-scroll">
            <table className="data-table">
              <thead><tr><th>Von</th><th></th><th>Nach</th><th>Code</th><th></th></tr></thead>
              <tbody>
                {rules.map((r) => (
                  <tr key={`${r.source}|${r.regex}`}>
                    <td className="mono">{r.source}{r.regex && <span className="regex-tag">Regex</span>}</td>
                    <td className="muted arrow-cell">→</td>
                    <td className="mono">{r.target}</td>
                    <td className="mono">{r.code}</td>
                    <td className="row-action">
                      <button className="icon-btn danger" title="Diese Weiterleitung entfernen" aria-label={`Weiterleitung ${r.source} entfernen`} disabled={isRunning} onClick={() => write("remove", [r.source])}>
                        <Icon name="delete" size={17} />
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      <div className="detail-card">
        <div className="detail-card-title">Weiterleitung hinzufügen</div>
        <div className="redirect-add-row">
          <label className="field-row grow">
            <span className="field-label">Von (alter Pfad)</span>
            <input className="field-input" type="text" placeholder="/alter-pfad" value={source} onChange={(e) => setSource(e.target.value)} {...noAutofix} />
          </label>
          <span className="redirect-arrow">→</span>
          <label className="field-row grow">
            <span className="field-label">Nach</span>
            <input className="field-input" type="text" placeholder="/neuer-pfad oder https://…" value={target} onChange={(e) => setTarget(e.target.value)} {...noAutofix}
              onKeyDown={(e) => { if (e.key === "Enter") add(); }} />
          </label>
          <label className="field-row">
            <span className="field-label">Code</span>
            <select className="field-input field-select" value={code} onChange={(e) => setCode(e.target.value)}>
              <option value="301">301 – dauerhaft</option>
              <option value="302">302 – vorübergehend</option>
              <option value="307">307</option>
              <option value="308">308</option>
            </select>
          </label>
          <button className="btn-primary with-icon" disabled={!addReady || isRunning} onClick={add}>
            <Icon name="add" size={17} />Hinzufügen
          </button>
        </div>
      </div>

      <div className="detail-card">
        <div className="detail-card-title">Mehrere auf einmal</div>
        <label className="checkbox-row">
          <input type="checkbox" checked={replace} onChange={(e) => setReplace(e.target.checked)} />
          <span>Vorhandene wpsite-Weiterleitungen ersetzen (statt zusammenführen)</span>
        </label>
        <label className="checkbox-row">
          <input type="checkbox" checked={deactivate} onChange={(e) => setDeactivate(e.target.checked)} />
          <span>Redirection-Plugin danach deaktivieren (nur wenn das Schreiben geklappt hat)</span>
        </label>
        <div className="detail-actions">
          <button className="btn-primary with-icon" disabled={isRunning} onClick={importCsv}><Icon name="upload_file" size={17} />CSV importieren …</button>
          <button className="btn-cancel with-icon" disabled={isRunning} onClick={() => write("migrate", bulkFlags())}><Icon name="alt_route" size={17} />Aus Redirection-Plugin übernehmen</button>
        </div>
        <p className="field-hint">CSV-Spalten: Quelle, Ziel, Code, Regex – Kopfzeile optional, Code standardmäßig 301.</p>
      </div>
    </div>
  );
}
