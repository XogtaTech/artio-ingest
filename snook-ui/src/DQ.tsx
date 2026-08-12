import { useEffect, useState } from "react";
import { api, type DQProblem, type DQSuggestion, type Field, type Proposal } from "./api";

/** The data quality gate.
 *
 * The engine validates only that `check` is a known name and `on_fail` is
 * fail-or-warn. It does not check the rule carries the fields its check needs —
 * so `{check: accepted_values, on_fail: fail}` with no column is a *valid
 * contract* that ships and enforces nothing. Confirmed against snook-run
 * directly. This editor will not produce that shape, and the API refuses to
 * render a contract containing it. */

type Rule = {
  check: string;
  column?: string;
  columns?: string[];
  values?: string[];
  pattern?: string;
  min?: number | null;
  max?: number | null;
  value?: number | null;
  on_fail: string;
};

const COLUMN_CHECKS = [
  "not_null", "accepted_values", "accepted_range", "matches_pattern", "max_length",
];
const AGGREGATE_CHECKS = ["unique", "row_count_min", "row_count_delta_pct_max"];

const needs = (check: string) => ({
  column: ["accepted_values", "accepted_range", "matches_pattern", "max_length"].includes(check),
  columns: ["not_null", "unique"].includes(check),
  values: check === "accepted_values",
  pattern: check === "matches_pattern",
  value: ["max_length", "row_count_min", "row_count_delta_pct_max"].includes(check),
  bounds: check === "accepted_range",
});

export function DQPanel({
  rules,
  fields,
  proposals,
  onChange,
}: {
  rules: Rule[];
  fields: Field[];
  proposals: Proposal[];
  onChange: (rules: Rule[]) => void;
}) {
  const [suggestions, setSuggestions] = useState<DQSuggestion[]>([]);
  const [problems, setProblems] = useState<DQProblem[]>([]);

  useEffect(() => {
    if (!fields.length) return;
    api.dqSuggest(fields, proposals).then((r) => setSuggestions(r.suggestions)).catch(() => {});
  }, [fields, proposals]);

  useEffect(() => {
    if (!rules.length) { setProblems([]); return; }
    api.dqValidate(rules, fields).then((r) => setProblems(r.problems)).catch(() => {});
  }, [rules, fields]);

  const patch = (i: number, p: Partial<Rule>) =>
    onChange(rules.map((r, j) => (j === i ? { ...r, ...p } : r)));

  const add = (check: string) => {
    const base: Rule = { check, on_fail: "fail" };
    if (needs(check).columns) base.columns = [];
    onChange([...rules, base]);
  };

  const problemsFor = (i: number) => problems.filter((p) => p.index === i);

  return (
    <section className="panel">
      <h2>7 · Data quality</h2>
      <p className="hint">
        Gates that run before the load commits. The engine checks only that the
        check name and <code>on_fail</code> are known — a rule missing its column
        passes <code>snook-run validate</code> and then silently checks nothing, so
        this editor enforces the shape and the API refuses to render one that is
        wrong. A gate somebody relies on and nothing enforces is worse than no gate.
      </p>

      {suggestions.length > 0 && (
        <div className="subpanel">
          <p className="hint" style={{ marginBottom: 10 }}>
            Suggested by the schema and the classification. Nothing is added until
            you choose it.
          </p>
          {suggestions.map((s, i) => {
            const suggested = s.rule as unknown as Rule;
            const already = rules.some(
              (r) => r.check === suggested.check &&
                     (r.column ?? "") === (suggested.column ?? ""));
            return (
              <div key={i} className="suggestion">
                <div>
                  <code>{suggested.check}</code>
                  {suggested.column && <code> · {suggested.column}</code>}
                  <div className="note">{s.why}</div>
                </div>
                <button
                  className="ghost"
                  disabled={already}
                  onClick={() => onChange([...rules, suggested])}
                >
                  {already ? "Added" : "Add"}
                </button>
              </div>
            );
          })}
        </div>
      )}

      <div className="row">
        <label className="lbl">add</label>
        <select value="" onChange={(e) => e.target.value && add(e.target.value)}>
          <option value="">column check…</option>
          {COLUMN_CHECKS.map((c) => <option key={c} value={c}>{c}</option>)}
        </select>
        <select value="" onChange={(e) => e.target.value && add(e.target.value)}>
          <option value="">aggregate check…</option>
          {AGGREGATE_CHECKS.map((c) => <option key={c} value={c}>{c}</option>)}
        </select>
      </div>

      {rules.length === 0 && (
        <p className="note" style={{ marginTop: 12 }}>
          No rules. The contract is valid without them — but an extract that silently
          returns nothing, or a column that quietly starts arriving null, will load
          without complaint.
        </p>
      )}

      {rules.map((rule, i) => {
        const n = needs(rule.check);
        const probs = problemsFor(i);
        return (
          <div className={probs.length ? "subpanel bad" : "subpanel"} key={i}>
            <div className="row" style={{ marginTop: 0 }}>
              <code>{rule.check}</code>

              {n.column && (
                <select
                  value={rule.column ?? ""}
                  onChange={(e) => patch(i, { column: e.target.value })}
                >
                  <option value="">column…</option>
                  {fields.map((f) => <option key={f.name} value={f.name}>{f.name}</option>)}
                </select>
              )}

              {n.values && (
                <input
                  className="text"
                  placeholder="accepted values, comma separated"
                  value={(rule.values ?? []).join(",")}
                  onChange={(e) => patch(i, {
                    values: e.target.value.split(",").map((v) => v.trim()).filter(Boolean),
                  })}
                />
              )}

              {n.pattern && (
                <input
                  className="text"
                  placeholder="regex"
                  value={rule.pattern ?? ""}
                  onChange={(e) => patch(i, { pattern: e.target.value })}
                />
              )}

              {n.value && (
                <input
                  className="text"
                  style={{ minWidth: 100 }}
                  type="number"
                  placeholder="value"
                  value={rule.value ?? ""}
                  onChange={(e) => patch(i, {
                    value: e.target.value === "" ? null : Number(e.target.value),
                  })}
                />
              )}

              {n.bounds && (
                <>
                  <input
                    className="text" style={{ minWidth: 90 }} type="number" placeholder="min"
                    value={rule.min ?? ""}
                    onChange={(e) => patch(i, {
                      min: e.target.value === "" ? null : Number(e.target.value),
                    })}
                  />
                  <input
                    className="text" style={{ minWidth: 90 }} type="number" placeholder="max"
                    value={rule.max ?? ""}
                    onChange={(e) => patch(i, {
                      max: e.target.value === "" ? null : Number(e.target.value),
                    })}
                  />
                </>
              )}

              <select value={rule.on_fail} onChange={(e) => patch(i, { on_fail: e.target.value })}>
                <option value="fail">fail</option>
                <option value="warn">warn</option>
              </select>

              <button className="ghost" onClick={() => onChange(rules.filter((_, j) => j !== i))}>
                Remove
              </button>
            </div>

            {n.columns && (
              <div className="chips" style={{ marginTop: 10 }}>
                {fields.map((f) => (
                  <button
                    key={f.name}
                    className="chip"
                    aria-pressed={(rule.columns ?? []).includes(f.name)}
                    onClick={() => patch(i, {
                      columns: (rule.columns ?? []).includes(f.name)
                        ? (rule.columns ?? []).filter((c) => c !== f.name)
                        : [...(rule.columns ?? []), f.name],
                    })}
                  >
                    {f.name}
                    {!f.nullable && <small>NOT NULL</small>}
                  </button>
                ))}
              </div>
            )}

            {probs.map((p, k) => <p className="warnline" key={k}>{p.problem}</p>)}
          </div>
        );
      })}
    </section>
  );
}
