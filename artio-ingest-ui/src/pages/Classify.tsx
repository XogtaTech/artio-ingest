import { Fragment, useState } from "react";
import type { ClassifyResult, Downgrade, Licence, Proposal, Region } from "./../api";

export type Decision = {
  accepted: boolean;
  dataClass: string;
  mode: string;
  tweakScope: string;
  /** mask mode: trailing alphanumeric characters left unmasked. */
  maskKeepLast?: number;
  // encrypt (Artio Keyring): whose value each row carries, and in what namespace.
  subjectColumn?: string;
  subjectType?: string;
  /** Present once someone has accepted that this PCI column is not descoped.
   *  Held here as well as on the server because every save rebuilds
   *  tokenization_columns from these decisions — without it, saving after
   *  acknowledging would quietly erase the acknowledgement. */
  downgrade?: Downgrade;
};

/** A PCI column can only be given the mode its class implies when a licensed
 *  vault exists. Without one it gets FPE, which does not descope — §4.4. */
export function isDowngrade(d: Decision, licensed: boolean): boolean {
  return d.dataClass === "pci" && !licensed && d.mode !== "none";
}

/** PCI in the clear, which no acknowledgement can rescue.
 *
 *  artio-run refuses a pci column with no protection outright — unlike fpe,
 *  which is a downgrade someone may accept by name. It was being offered the
 *  acknowledgement flow anyway, so the refusal arrived three screens later at
 *  validate, after the classification had been accepted and the destination
 *  filled in. */
export function isUnprotectedPci(d: Decision): boolean {
  return d.dataClass === "pci" && (!d.mode || d.mode === "none");
}

/** The loud half of the loud downgrade.
 *
 *  §4.4's trap: a user classifies a card column as PCI, has no vault licence,
 *  gets FPE, and believes they are descoped. They are not. So this says what is
 *  true in the words that matter, and takes a name — "a deliberate act,
 *  recorded with identity and timestamp", not a dismissible toast.
 */
function DowngradeNotice({
  column, decision, licence, onAcknowledge,
}: {
  column: string;
  decision: Decision;
  licence: Licence | null;
  onAcknowledge: (column: string, acknowledgedBy: string) => Promise<void>;
}) {
  const [who, setWho] = useState("");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const done = decision.downgrade;

  if (done) {
    return (
      <div className="downgrade acknowledged">
        <strong>{column}</strong> is classified PCI and protected with FPE, which
        does <strong>not</strong> provide PCI descoping. Accepted by{" "}
        <span className="mono">{done.acknowledged_by}</span> at{" "}
        <span className="mono">{done.acknowledged_at}</span>. Reported on every run.
      </div>
    );
  }

  return (
    <div className="downgrade">
      <p>
        <strong>{column}</strong> classified PCI. <span className="mono">vault-token</span>{" "}
        requires a licensed vault — {licence?.detail ?? "none configured"}. This
        contract will use FPE, which does <strong>not</strong> provide PCI
        descoping: FPE is reversible with the key, so the protection leans on key
        custody rather than on the value being absent.
      </p>
      <p className="muted">
        artio-run refuses this contract until someone accepts that, by name. It is
        recorded in the contract and reported on every run.
      </p>
      <div className="inline-actions">
        <input
          value={who}
          onChange={(e) => setWho(e.target.value)}
          placeholder="who is accepting this"
          aria-label={`acknowledge ${column} as not descoped`}
        />
        <button
          disabled={busy || !who.trim()}
          onClick={async () => {
            setBusy(true); setErr(null);
            try { await onAcknowledge(column, who.trim()); }
            catch (e) { setErr(e instanceof Error ? e.message : String(e)); }
            finally { setBusy(false); }
          }}
        >
          {busy ? "Recording…" : "Accept: not descoped"}
        </button>
      </div>
      {err && <p className="status-text error">{err}</p>}
    </div>
  );
}

function verdict(p: Proposal): { cls: string; text: string } {
  if (p.free_text && p.name_entities.length === 0) return { cls: "dlp", text: "DLP rule" };
  switch (p.agreement) {
    case "agree": return { cls: "agree", text: "agree" };
    case "disagree": return { cls: "disagree", text: "disagree" };
    case "names-only": return { cls: "names-only", text: "name only" };
    case "values-only": return { cls: "values-only", text: "values only" };
    default: return { cls: "none", text: "—" };
  }
}

/** Whether a column has to be looked at before the contract is signed.
 *
 *  A hundred-column feed is unreadable as one list: the eye slides over it and
 *  the two columns that matter are in the middle. So the ones the classifier
 *  found something in, or disagreed with itself about, or that carry a
 *  hazardous decision, are shown; the rest are counted and folded away behind
 *  a button that has to be pressed.
 *
 *  Quiet is a strong claim: nothing matched by value, nothing by name, not
 *  free text, and no decision attached. Anything less than that is shown.
 */
export function needsAttention(p: Proposal, d: Decision | undefined, licensed: boolean): boolean {
  if (d && (isDowngrade(d, licensed) || isUnprotectedPci(d))) return true;
  if (d) return true;
  return Boolean(p.entity) || p.name_entities.length > 0 || p.free_text;
}

/** Whether a column can be accepted without being read one at a time.
 *
 *  The screen's whole posture is that nothing is pre-accepted, and a bulk
 *  button is the obvious way to destroy that. So this is deliberately narrow,
 *  and narrow in the direction of refusing: it covers the case where the
 *  classifier found the same thing by value and by name, called it personal
 *  data, and proposed a protection for it — a reviewer ticking those one by
 *  one is performing agreement, not judgement.
 *
 *  Everything with a decision in it stays manual. PCI never qualifies, whether
 *  or not a vault is licensed, because the one class where being wrong is a
 *  reportable event is the one class worth a click each. Nor does a
 *  disagreement between name and values, nor free text carrying a DLP rule,
 *  nor a column somebody chose to leave in the clear, nor encrypt — which is
 *  not finished until a subject column is named, and cannot be by a button.
 */
export function isUncontested(p: Proposal, d: Decision | undefined, licensed: boolean): boolean {
  if (!d || d.accepted) return false;
  if (d.dataClass !== "pii") return false;
  if (!d.mode || d.mode === "none") return false;
  if (d.mode === "encrypt") return false;
  if (p.free_text) return false;
  if (p.agreement !== "agree") return false;
  // Unreachable behind the pii check above, and kept anyway: these two are the
  // definition of a column that must be looked at, and if the class rule is
  // ever loosened they are what stops this quietly becoming a door.
  if (isDowngrade(d, licensed) || isUnprotectedPci(d)) return false;
  return true;
}

/** The signature box for the folded columns.
 *
 *  Its own component because its state is its own: typed into the page, every
 *  keystroke re-rendered a hundred table rows and three hundred form controls
 *  with it. Nothing above needs to know what is half-typed.
 */
function FoldedSignature({
  count, onSign,
}: { count: number; onSign: (by: string, count: number) => void }) {
  const [who, setWho] = useState("");
  return (
    <div className="inline-actions">
      <input
        value={who}
        onChange={(e) => setWho(e.target.value)}
        placeholder="who read these"
        aria-label={`sign for the ${count} folded columns`}
      />
      <button disabled={!who.trim()} onClick={() => onSign(who.trim(), count)}>
        Reviewed: none of these {count} needs classifying
      </button>
    </div>
  );
}

/** One row of the classification table.
 *
 *  Deliberately not memoised. It looks like it should be — four hundred rows,
 *  each with selects — but a row without a decision is four cells of text, and
 *  only the classified columns carry a control. Measured at 402 columns,
 *  memoising made no difference outside the noise, so it is not here: an
 *  optimisation that cannot be measured is a comment that lies.
 */
function ColumnRow({
  p, pos, d, licensed, licence, columns, onDecide, onAcknowledge,
}: {
  p: Proposal;
  pos: number;
  d: Decision | undefined;
  licensed: boolean;
  licence: Licence | null;
  /** Every column, for the subject-column picker. The array's identity is
   *  stable between renders, so naming it here does not defeat the memo. */
  columns: Proposal[];
  onDecide: (column: string, patch: Partial<Decision>) => void;
  onAcknowledge: (column: string, acknowledgedBy: string) => Promise<void>;
}) {
          const v = verdict(p);
                  const downgraded = d ? isDowngrade(d, licensed) : false;
          const bare = d ? isUnprotectedPci(d) : false;
          return (
            // Keyed on the fragment, not on the row inside it: a key on
            // a child of the returned element is not the key React
            // asked for, and it warned about every classified column.
            <Fragment key={p.column}>
            <tr className={downgraded || bare ? "row-warn" : undefined}>
              <td className="num mono">{pos}</td>
      <td className="mono"><strong>{p.column}</strong></td>
              <td>
                {p.entity ? (
                  <>
                    <span className="mono">{p.entity}</span>
                    <small>{p.mean_score.toFixed(2)} · {(p.hit_rate * 100).toFixed(0)}%</small>
                  </>
                ) : <span className="status-text muted">—</span>}
              </td>
              <td className="mono">
                {p.name_entities.length ? p.name_entities.join(", ")
                  : <span className="status-text muted">—</span>}
              </td>
              <td>
                <span className={`verdict ${v.cls}`}>{v.text}</span>
                {p.note && <small>{p.note}</small>}
              </td>
              <td>
                {d ? (
                  <div className="inline-actions">
                    <select
                      aria-label={`Data class for ${p.column}`}
                      value={d.dataClass}
                      onChange={(e) => onDecide(p.column, { dataClass: e.target.value })}
                    >
                      <option value="pci">pci</option>
                      <option value="pii">pii</option>
                    </select>
                    <select
                      aria-label={`Protection for ${p.column}`}
                      value={d.mode}
                      onChange={(e) => onDecide(p.column, { mode: e.target.value })}
                      title="What is done to the value. Classification is
                             recorded either way."
                    >
                      {/* Offered only when it can actually be honoured.
                          Leaving it selectable without a vault produces
                          a contract artio-run refuses, and the author
                          finds out two screens later.

                          The vault mints a surrogate for a card number
                          and nothing else: an email sent to it comes
                          back "malformed PAN at index 0" from the
                          vault, at run time, with the contract already
                          written and validated. */}
                      <option
                        value="vault-token"
                        disabled={!licensed || d.dataClass !== "pci"}
                      >
                        vault-token
                        {!licensed
                          ? " — needs a licensed vault"
                          : d.dataClass !== "pci"
                            ? " — card numbers only"
                            : ""}
                      </option>
                      <option value="fpe">fpe</option>
                      <option value="encrypt" disabled={d.dataClass !== "pii"}>
                        encrypt — Artio Keyring, erasable per person
                        {d.dataClass !== "pii" ? " (pii only)" : ""}
                      </option>
                      <option value="pseudonymize">pseudonymize — joinable surrogate</option>
                      <option value="mask">mask — shape only</option>
                      <option value="none">none — in the clear</option>
                    </select>
                    {(d.mode === "fpe" || d.mode === "pseudonymize") && (
                      <select
                        aria-label={`Tweak scope for ${p.column}`}
                        value={d.tweakScope}
                        onChange={(e) => onDecide(p.column, { tweakScope: e.target.value })}
                        title={d.mode === "pseudonymize"
                          ? "How far the same surrogate may be joined"
                          : undefined}
                      >
                        <option value="column">column</option>
                        <option value="dataset">dataset</option>
                        <option value="shared">shared</option>
                      </select>
                    )}
                    {d.mode === "encrypt" && (
                      <>
                        <select
                          aria-label={`Subject column for ${p.column}`}
                          value={d.subjectColumn ?? ""}
                          onChange={(e) => onDecide(p.column, { subjectColumn: e.target.value })}
                          title="The column carrying the person's identifier: the key is theirs, which is what makes erasure possible"
                        >
                          <option value="">subject column…</option>
                          {columns.filter((c) => c.column !== p.column).map((c) => (
                            <option key={c.column} value={c.column}>{c.column}</option>
                          ))}
                        </select>
                        <input
                          aria-label={`Subject type for ${p.column}`}
                          value={d.subjectType ?? ""}
                          placeholder="subject type (customer, patient…)"
                          title="Namespaces the identifier so customer 7 and patient 7 do not share a key"
                          onChange={(e) => onDecide(p.column, { subjectType: e.target.value })}
                        />
                      </>
                    )}
                    {d.mode === "mask" && (
                      <input
                        aria-label={`Unmasked trailing characters for ${p.column}`}
                        type="number"
                        min={0}
                        max={32}
                        placeholder="0"
                        title="Trailing characters left unmasked (0 = hide all)"
                        onChange={(e) =>
                          onDecide(p.column, {
                            maskKeepLast: Math.max(0, Math.min(32, Number(e.target.value) || 0)),
                          })
                        }
                        style={{ width: 56 }}
                      />
                    )}
                  </div>
                ) : (
                  // The classifier proposed nothing here. A reviewer
                  // who knows the column can still declare it: a date
                  // of birth the recognisers never fire on is personal
                  // data all the same, and a declaration that cannot
                  // be made in the UI gets made by editing YAML later,
                  // outside the evidence trail.
                  <button
                    type="button"
                    className="link-button"
                    title="Declare this column by hand: the classifier proposed nothing, and you know what it holds"
                    onClick={() => onDecide(p.column, { accepted: false, dataClass: "pii", mode: "none", tweakScope: "" })}
                  >
                    classify by hand
                  </button>
                )}
              </td>
              <td>
                {d ? (
                  <input
                    type="checkbox"
                    checked={d.accepted}
                    onChange={(e) => onDecide(p.column, { accepted: e.target.checked })}
                    aria-label={`accept ${p.column}`}
                  />
                ) : <span className="status-text muted">—</span>}
              </td>
            </tr>
            {bare && (
              <tr className="row-warn">
                <td colSpan={7}>
                  <p className="form-error" style={{ margin: 0 }}>
                    <strong>{p.column}</strong> is classified PCI and
                    carries no protection. artio-run refuses that — it is
                    not a downgrade somebody can accept, it is a card
                    number written to the warehouse in the clear. Choose
                    fpe, or vault-token with a licensed vault.
                  </p>
                </td>
              </tr>
            )}
            {downgraded && d && (
              <tr className="row-warn">
                <td colSpan={7}>
                  <DowngradeNotice
                    column={p.column}
                    decision={d}
                    licence={licence}
                    onAcknowledge={onAcknowledge}
                  />
                </td>
              </tr>
            )}
            </Fragment>
          );
}

export function ClassifyPage({
  regions, selectedRegions, onToggleRegion, connection, sourceLabel,
  foldedReview, onReviewFolded,
  result, decisions, onDecide, onAcceptMany, onClearAcceptances, onRun, busy,
  licence, onAcknowledge,
}: {
  regions: Region[];
  selectedRegions: string[];
  onToggleRegion: (code: string) => void;
  connection: string;
  licence: Licence | null;
  /** Records the acknowledgement and returns once it is stored. */
  onAcknowledge: (column: string, acknowledgedBy: string) => Promise<void>;
  /** Who read the folded columns, and how many there were when they did.
   *  Held above this page because the contract step refuses to save without
   *  it: a review nobody is named for is not a review. */
  foldedReview: { by: string; at: string; count: number } | null;
  onReviewFolded: (by: string, count: number) => void;
  /** What is actually being read. A file source has no connection, so
   *  naming one as the prerequisite told people to go and do something
   *  that no longer applies. */
  sourceLabel: string;
  result: ClassifyResult | null;
  decisions: Record<string, Decision>;
  onDecide: (column: string, patch: Partial<Decision>) => void;
  /** Tick accept on exactly these columns, changing nothing else about them. */
  onAcceptMany: (columns: string[]) => void;
  /** Untick every acceptance. The way back from a bulk action, in one press. */
  onClearAcceptances: () => void;
  onRun: () => void;
  busy: boolean;
}) {
  // One row, used by both tables below. It was written inline in a single
  // map; two lists need the same row, and copying a hundred lines of markup
  // to get one is how the two drift apart.
  // Rows are a component, declared above this one.

  const [quietOpen, setQuietOpen] = useState(false);
  const [search, setSearch] = useState("");
  const [reviewFilter, setReviewFilter] = useState("all");
  // Position is the column's place in the source, held behind the scenes and
  // shown as a number: it is short, it is stable, and it survives the list
  // being split in two — #47 is the forty-seventh column whichever table it
  // is sitting in.
  const licensed = licence?.licensed ?? false;
  const rows = (result?.columns ?? []).map((p, i) => ({ p, pos: i + 1 }));
  const attention = rows.filter(({ p }) => needsAttention(p, decisions[p.column], licensed));
  const quiet = rows.filter(({ p }) => !needsAttention(p, decisions[p.column], licensed));
  // A review is of a particular list. Re-running the classifier can change
  // what is folded, and a signature against the old count would be a
  // signature against columns nobody saw.
  const reviewed = Boolean(foldedReview) && foldedReview!.count === quiet.length;
  const accepted = Object.values(decisions).filter((d) => d.accepted).length;
  const decidable = Object.keys(decisions).length;
  // Over every row, never the filtered view. Same rule as the folded
  // signature: a bulk act is against a population, and one computed from
  // whatever is on screen would mean a search box could change what a press
  // of the button did.
  const uncontested = rows.filter(({ p }) => isUncontested(p, decisions[p.column], licensed));
  // Filtering is a view, never a decision or a new review population. Counts,
  // source positions and the signature always refer to the original split.
  const needle = search.trim().toLowerCase();
  const hasFilters = Boolean(needle) || reviewFilter !== "all";
  const matches = ({ p }: { p: Proposal }) => {
    const d = decisions[p.column];
    const needs = needsAttention(p, d, licensed);
    const statusMatches = reviewFilter === "all"
      || (reviewFilter === "attention" && needs)
      || (reviewFilter === "pending" && (needs ? !d?.accepted : !reviewed))
      || (reviewFilter === "accepted" && d?.accepted)
      || (reviewFilter === "quiet" && !needs);
    return statusMatches && [p.column, p.entity, ...p.name_entities, p.agreement,
      p.note, d?.dataClass ?? p.class, d?.mode ?? p.mode]
      .some((value) => (value ?? "").toLowerCase().includes(needle));
  };
  const shownAttention = attention.filter(matches);
  const shownQuiet = quiet.filter(matches);
  const clearFilters = () => { setSearch(""); setReviewFilter("all"); };

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Classify</h2>
          <p>
            Proposals only. Every column needs vetting by someone who knows what it
            holds — a classifier sees shapes, not meaning.
          </p>
        </div>

      </div>

      {!sourceLabel ? (
        <p className="inline-notice" style={{ margin: 0 }}>
          Choose what this pipeline reads on the Source page first.
        </p>
      ) : (
        <p className="inline-notice" style={{ margin: 0 }}>
          Reading <code>{sourceLabel}</code>.
        </p>
      )}

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Jurisdictions</span>
            <h3>{selectedRegions.length + 1} selected</h3>
          </div>
          {result && (
            <span className="status-text muted">
              {result.rows_sampled} rows · {result.recognizers_registered} recognisers
            </span>
          )}
        </header>
        <div className="panel-body">
          <div className="pills">
            {regions.map((r) => {
              const locked = r.code === "GLOBAL";
              return (
                <button
                  key={r.code}
                  className="pill"
                  aria-pressed={locked || selectedRegions.includes(r.code)}
                  data-locked={locked}
                  onClick={() => onToggleRegion(r.code)}
                  title={r.actionable_entities.join(", ") || "nothing this platform acts on"}
                >
                  {r.name}
                  <small>{r.actionable_entities.length}</small>
                </button>
              );
            })}
          </div>

          <details className="disclosure">
            <summary>Why this matters more than it looks</summary>
            <div className="disclosure-body">
              <p>
                Presidio ships US-only, so leaving this alone means no <code>CA_SIN</code> —
                and a missing recogniser is invisible, because a column that returns
                nothing looks exactly like a column with nothing in it.
              </p>
              <p>
                Selecting everything is not safer. <code>AU_TFN</code> matches Canadian
                SINs, both being nine-digit checksummed identifiers; measured at 10% of
                rows on the test bed. Pick the jurisdictions the data actually spans.
              </p>
            </div>
          </details>
        </div>
      </div>

      {result && (
        <div className="panel classification-review">
          <header>
            <div>
              <span className="eyebrow">Review</span>
              <h3>{accepted} of {decidable} accepted</h3>
            <small className="status-text muted">
              {attention.length} need attention · {quiet.length} quiet
            </small>
            </div>
            <span className="status-text muted">nothing is pre-accepted</span>
          </header>
          <div className="review-toolbar">
            <label>Find a column
              <input type="search" className="text" aria-label="Search classification columns"
                placeholder="Column, entity, class or protection…" value={search}
                onChange={(e) => setSearch(e.target.value)} />
            </label>
            <label>Review status
              <select aria-label="Filter by review status" value={reviewFilter}
                onChange={(e) => setReviewFilter(e.target.value)}>
                <option value="all">All columns</option>
                <option value="attention">Needs attention</option>
                <option value="pending">Awaiting review</option>
                <option value="accepted">Accepted decisions</option>
                <option value="quiet">Folded columns</option>
              </select>
            </label>
            {hasFilters && <button className="secondary-button" onClick={clearFilters}>Clear filters</button>}
            <p className="review-match-count" role="status">
              {shownAttention.length + shownQuiet.length} of {rows.length} match
              {shownQuiet.length > 0 && ` · ${shownQuiet.length} in folded review`}
            </p>
          </div>

          {(uncontested.length > 0 || accepted > 0) && (
            <div className="bulk-bar">
              <div>
                <p role="status">
                  <strong>{uncontested.length} uncontested</strong> of {rows.length} columns
                </p>
                <small className="status-text muted">
                  {uncontested.length > 0
                    ? `Personal data, agreed by value and by name, with a protection already
                       proposed. Never PCI, never a disagreement, never a column left in the
                       clear — and counted over all ${rows.length}, not this filtered view.`
                    : "Everything still open needs reading one at a time."}
                </small>
              </div>
              <div className="inline-actions">
                <button
                  className="secondary-button"
                  data-testid="bulk-accept"
                  disabled={uncontested.length === 0}
                  title="Ticks accept on these columns and changes nothing else about them"
                  onClick={() => onAcceptMany(uncontested.map(({ p }) => p.column))}
                >
                  {uncontested.length > 0
                    ? `Accept the ${uncontested.length} uncontested`
                    : "Nothing to accept in bulk"}
                </button>
                {accepted > 0 && (
                  <button className="link-button" onClick={onClearAcceptances}>
                    Clear all {accepted} acceptances
                  </button>
                )}
              </div>
            </div>
          )}
          <div className="table-scroll" tabIndex={0} role="region" aria-label="Attention columns table">
            <table>
              <thead>
                <tr>
                  <th className="num">#</th>
                  <th>Column</th><th>By values</th><th>By name</th>
                  <th>Verdict</th><th>Class / protection</th><th>Accept</th>
                </tr>
              </thead>
              <tbody>
                {shownAttention.map(({ p, pos }) => (
                  <ColumnRow key={p.column} p={p} pos={pos} d={decisions[p.column]}
                             licensed={licensed} licence={licence}
                             columns={result.columns} onDecide={onDecide} onAcknowledge={onAcknowledge} />
                ))}
                {shownAttention.length === 0 && (
                  <tr>
                    <td colSpan={7}>
                      <span className="status-text muted">
                        {hasFilters ? "No attention columns match this view. Clear filters to see all columns; folded review remains below."
                          : "The classifier found nothing in any column. That is a result worth doubting before it is accepted — open the rest below."}
                      </span>
                    </td>
                  </tr>
                )}
              </tbody>
            </table>
          </div>

          {quiet.length > 0 && (
            <div className="panel-body quiet-block">
              {reviewed ? (
                <p className="inline-notice" style={{ margin: 0 }}>
                  {quiet.length} folded columns reviewed by{" "}
                  <span className="mono">{foldedReview!.by}</span> at{" "}
                  <span className="mono">{foldedReview!.at}</span>.
                </p>
              ) : (
                <p className="inline-notice" style={{ margin: 0 }}>
                  <strong>{quiet.length} columns are folded away.</strong> The
                  classifier found nothing in them, which is not the same as
                  there being nothing there — a recogniser that was never
                  registered returns nothing, and so does an empty column. They
                  have to be opened, read, and signed for before this contract
                  can be saved.
                </p>
              )}
              <button
                className="secondary-button"
                aria-expanded={quietOpen}
                aria-controls="folded-columns"
                onClick={() => setQuietOpen((o) => !o)}
              >
                {quietOpen ? "Hide" : `Review the remaining ${quiet.length}`}
              </button>

              {quietOpen && (
                <div id="folded-columns" className="folded-columns">
                  <p className="muted">Showing {shownQuiet.length} of {quiet.length} folded columns. A signature covers all {quiet.length}, not just search results.</p>
                  <div className="table-scroll" tabIndex={0} role="region" aria-label="Folded columns table">
                    <table>
                      <thead>
                        <tr>
                          <th className="num">#</th>
                          <th>Column</th><th>By values</th><th>By name</th>
                          <th>Verdict</th><th>Class / protection</th><th>Accept</th>
                        </tr>
                      </thead>
                      <tbody>
                        {shownQuiet.map(({ p, pos }) => (
                          <ColumnRow key={p.column} p={p} pos={pos} d={decisions[p.column]}
                                     licensed={licensed} licence={licence}
                                     columns={result.columns} onDecide={onDecide} onAcknowledge={onAcknowledge} />
                        ))}
                        {!shownQuiet.length && <tr><td colSpan={7}>No folded columns match this view.</td></tr>}
                      </tbody>
                    </table>
                  </div>
                  {!reviewed && !hasFilters && (
                    <FoldedSignature count={quiet.length} onSign={onReviewFolded} />
                  )}
                  {!reviewed && hasFilters && <p className="inline-notice">
                    Clear filters to read the full folded list before signing. No review has been recorded.
                  </p>}
                </div>
              )}
            </div>
          )}
        </div>
      )}
      {!result && <section className="empty review-empty" aria-label="Classification not run">
        <span aria-hidden="true">◈</span>
        <h3>Make every column a deliberate decision</h3>
        <p>{sourceLabel ? "Run classification to inspect proposals, compare evidence and record your review."
          : "Choose a source and read its schema to give this review a starting point."}</p>
        <small>Nothing is automatically accepted. You can revisit any authoring page.</small>
      </section>}
    </div>
  );
}
