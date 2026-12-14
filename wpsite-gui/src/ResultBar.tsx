import { ReactNode, useEffect, useRef, useState } from "react";
import Icon, { IconName } from "./Icon";
import { copyText } from "./ClientProfile";

// The result bar (ported from the mandos GUI): the fixed bottom third of the workspace.
// "Ergebnis" shows what the last action came to, in plain words (one card, no history);
// "Terminal" slides the bar up to half the height and shows wpsite's full, unabridged
// output — nothing is lost. Same place, same shape for every action, so people know where
// to look. The tab is controlled by the app, so a result card can offer "Terminal ansehen".

export type Status = "run" | "ok" | "warn" | "err";
export type ResultTab = "result" | "term";

export interface NextStep {
  label: string;
  icon?: IconName;
  ghost?: boolean;
  onClick: () => void;
}

export interface Outcome {
  status: Status;
  context: string; // e.g. "Backup · acme"
  title: string;
  text?: ReactNode;
  next?: NextStep[];
}

const WORD: Record<Status, string> = {
  run: "Läuft",
  ok: "Erfolgreich",
  warn: "Mit Hinweis",
  err: "Fehlgeschlagen",
};

// Shape AND colour per outcome, so it reads without colour too.
export function StatusIcon({ status, size = 32 }: { status: Status; size?: number }) {
  const s = { width: size, height: size, flexShrink: 0 } as const;
  if (status === "ok") return (
    <svg style={s} viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="11" fill="var(--res-ok)" /><path d="M7 12.4l3.3 3.3L17 9" fill="none" stroke="#fff" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" /></svg>
  );
  if (status === "warn") return (
    <svg style={s} viewBox="0 0 24 24" aria-hidden="true"><path d="M10.3 2.9a2 2 0 0 1 3.4 0l9.4 16.3a2 2 0 0 1-1.7 3H2.6a2 2 0 0 1-1.7-3z" fill="var(--res-warn)" /><path d="M12 8.5v5.5" stroke="#3a2a00" strokeWidth="2.4" strokeLinecap="round" /><circle cx="12" cy="17.6" r="1.4" fill="#3a2a00" /></svg>
  );
  if (status === "err") return (
    <svg style={s} viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="11" fill="var(--res-err)" /><path d="M8 8l8 8M16 8l-8 8" stroke="#fff" strokeWidth="2.4" strokeLinecap="round" /></svg>
  );
  return (
    <svg style={s} viewBox="0 0 24 24" aria-hidden="true" className="res-spin"><circle cx="12" cy="12" r="9.5" fill="none" stroke="rgba(0,0,0,.12)" strokeWidth="3" /><path d="M12 2.5a9.5 9.5 0 0 1 9.5 9.5" fill="none" stroke="var(--color-main)" strokeWidth="3" strokeLinecap="round" /></svg>
  );
}

// Terminal colouring by line, following wpsite's log prefixes (common.sh: ✓ ok, • info,
// ! warn, ✗ error) plus the GUI's own command / end lines.
function lineClass(l: string): string {
  if (l.startsWith("$ ")) return "t-cmd";
  if (l.startsWith("Befehl erfolgreich") || l.startsWith("Befehl mit Status") || l.startsWith("[Kopiert]")) return "t-dim";
  if (/^✗ |^\[(GUI-)?Fehler\]|^Fehler/.test(l)) return "t-err";
  if (/^! /.test(l)) return "t-warn";
  if (/^✓ /.test(l)) return "t-ok";
  if (/^\[/.test(l)) return "t-dim";
  return "";
}

export default function ResultBar({ result, running, logs, tab, onTab, onDismiss, onClear }: {
  result: Outcome | null;
  running: boolean;
  logs: string;
  tab: ResultTab;
  onTab: (t: ResultTab) => void;
  onDismiss: () => void;
  onClear: () => void;
}) {
  const [copied, setCopied] = useState(false);
  const preRef = useRef<HTMLPreElement>(null);

  useEffect(() => {
    if (preRef.current) preRef.current.scrollTop = preRef.current.scrollHeight;
  }, [logs, tab]);
  useEffect(() => {
    if (!copied) return;
    const t = setTimeout(() => setCopied(false), 1300);
    return () => clearTimeout(t);
  }, [copied]);

  const lines = logs.replace(/\n+$/, "").split("\n");

  return (
    <section className={`result-bar ${tab === "term" ? "term" : ""}`}>
      <div className="result-bar-head">
        <div className="result-seg" role="tablist">
          <button role="tab" aria-selected={tab === "result"} className={tab === "result" ? "on" : ""} onClick={() => onTab("result")}>
            Ergebnis
          </button>
          <button role="tab" aria-selected={tab === "term"} className={tab === "term" ? "on" : ""} onClick={() => onTab("term")}>
            <Icon name="terminal" size={14} />Terminal
            {running && tab !== "term" && <span className="result-live" />}
          </button>
        </div>
        {running && <span className="terminal-running"><span className="spinner" />Befehl läuft</span>}
      </div>

      <div className="result-bar-body">
        <div className={`result-pane ${tab === "result" ? "" : "hidden"}`} role="status" aria-live="polite">
          {result ? (
            <div key={`${result.context}|${result.status}|${result.title}`} className={`res res-${result.status}`}>
              <StatusIcon status={result.status} />
              <div className="res-main">
                <span className="res-word">{WORD[result.status]} · <span className="res-ctx">{result.context}</span></span>
                <h3 className="res-title">{result.title}</h3>
                {result.text && <div className="res-text">{result.text}</div>}
              </div>
              {result.status !== "run" && (
                <button className="res-x" onClick={onDismiss} title="Ausblenden" aria-label="Ergebnis ausblenden">
                  <Icon name="close" size={18} />
                </button>
              )}
              {result.next && result.next.length > 0 && result.status !== "run" && (
                <div className="res-actions">
                  {result.next.map((n) => (
                    <button key={n.label} className={n.ghost ? "res-btn ghost" : "res-btn"} onClick={n.onClick}>
                      {n.icon && <Icon name={n.icon} size={15} />}{n.label}
                    </button>
                  ))}
                </div>
              )}
            </div>
          ) : (
            <div className="res res-idle">
              <div className="res-main">
                <div className="res-text"><b>Bereit.</b> Wenn du eine Aktion startest, erscheint ihr Ergebnis immer hier.</div>
              </div>
            </div>
          )}
        </div>

        <div className={`result-pane ${tab === "term" ? "" : "hidden"}`}>
          <div className="term-panel">
            <div className="term-top">
              <span>wpsite · Terminal</span>
              <span>
                <button onClick={async () => setCopied(await copyText(logs))} disabled={!logs}>{copied ? "Kopiert" : "Kopieren"}</button>
                <button onClick={onClear} disabled={!logs}>Leeren</button>
              </span>
            </div>
            <pre ref={preRef} className="term-pre">
              {logs
                ? lines.map((l, i) => <span key={i} className={lineClass(l)}>{i > 0 && l.startsWith("$ ") ? "\n" : ""}{l}{"\n"}</span>)
                : <span className="t-dim">Noch keine Ausgabe. Hier steht alles, was wpsite ausgibt – vollständig und ungekürzt.</span>}
            </pre>
          </div>
        </div>
      </div>
    </section>
  );
}
