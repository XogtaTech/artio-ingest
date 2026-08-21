import { useEffect, useState } from "react";
import { api, type BrowseListing } from "./../api";

/** Click through directories and pick a contract file.
 *
 * Not the browser's own file picker: that hands back contents and withholds the
 * path, and the API resolves a contract *by* path — it reads the copybook beside
 * it, records source.data, hands the path to snook-run. So the server lists and
 * this navigates.
 *
 * Files show what they are, not just what they are called. Six files named
 * contract.yaml are indistinguishable by name; annotated with flow, target and
 * tokenized-column count they are not. */
export function FilePicker({
  onPick,
  busy,
  onPickDir,
  pickDirLabel = "Save here",
}: {
  onPick: (path: string) => void;
  busy: boolean;
  /** Choose the directory currently open, rather than a file inside it.
   *
   *  Saving needs a folder — the file is named after the pipeline — and
   *  navigating to a folder is the same act whether you are opening something
   *  in it or writing something into it. One picker, two ways out. */
  onPickDir?: (path: string) => void;
  pickDirLabel?: string;
}) {
  const [listing, setListing] = useState<BrowseListing | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  const go = (path?: string) => {
    setLoading(true);
    setError(null);
    api
      .browse(path)
      .then(setListing)
      .catch((e) => setError(e instanceof Error ? e.message : String(e)))
      .finally(() => setLoading(false));
  };

  useEffect(() => { go(); }, []);

  // Each ancestor is a click target, so getting back out never needs retyping.
  const crumbs = (() => {
    if (!listing) return [];
    const root = listing.roots.find((r) => listing.path.startsWith(r)) ?? "/";
    const rest = listing.path.slice(root.length).split("/").filter(Boolean);
    let acc = root;
    return [{ label: root.split("/").pop() || root, path: root }].concat(
      rest.map((seg) => { acc = `${acc}/${seg}`; return { label: seg, path: acc }; }),
    );
  })();

  return (
    <div className="picker">
      <div className="picker-bar">
        <button
          className="link-button"
          onClick={() => listing?.parent && go(listing.parent)}
          disabled={!listing?.parent || loading}
          title="Up one directory"
        >
          ↑
        </button>
        <div className="crumbs">
          {crumbs.map((c, i) => (
            <span key={c.path}>
              {i > 0 && <i>/</i>}
              <button className="link-button" onClick={() => go(c.path)} disabled={loading}>
                {c.label}
              </button>
            </span>
          ))}
        </div>
        <button className="link-button" onClick={() => go(listing?.path)} disabled={loading}>
          {loading ? "…" : "Reload"}
        </button>
        {onPickDir && (
          <button
            className="primary-button"
            onClick={() => listing && onPickDir(listing.path)}
            disabled={!listing || loading || busy}
            title={listing ? `Write into ${listing.path}` : undefined}
          >
            {pickDirLabel}
          </button>
        )}
      </div>

      {error && <p className="form-error" style={{ margin: "8px 0 0" }}>{error}</p>}

      <div className="picker-list">
        {listing?.dirs.map((d) => (
          <button key={d.path} className="picker-row" onClick={() => go(d.path)} disabled={loading}>
            <span className="picker-icon">▸</span>
            <span>{d.name}</span>
          </button>
        ))}

        {onPickDir && !!listing?.files.length && (
          // Which contracts are already here is the useful part; the list of
          // them is not, when the act on offer is choosing the folder.
          <p className="empty-inline" style={{ padding: "10px 12px", margin: 0 }}>
            {listing.files.filter((f) => f.contract).length} contract
            {listing.files.filter((f) => f.contract).length === 1 ? "" : "s"} already here
          </p>
        )}
        {!onPickDir && listing?.files.map((f) => (
          <button
            key={f.path}
            className={`picker-row${f.contract ? " is-contract" : ""}`}
            onClick={() => onPick(f.path)}
            disabled={busy || !!onPickDir}
          >
            <span className="picker-icon">{f.contract ? "◫" : "·"}</span>
            <span>{f.name}</span>
            {f.contract ? (
              <small className="mono">
                {f.contract.flow ?? "?"} → {f.contract.table ?? "?"}
                {f.contract.tokenized_columns > 0 &&
                  ` · ${f.contract.tokenized_columns} tokenized`}
              </small>
            ) : (
              // Said plainly rather than hidden: a YAML that is not a contract
              // is still worth showing, because a missing file is the thing
              // people go looking for when a load fails.
              <small className="status-text">not a contract</small>
            )}
          </button>
        ))}

        {/* A folder of folders and no files looked like a broken listing: the
            filter is invisible, so "my contract is not here" and "only YAML is
            shown" are the same picture. Said either way now. */}
        {listing && !listing.files.length && (
          <p className="empty-inline" style={{ padding: "14px 12px" }}>
            {listing.dirs.length
              ? "No contract files in this folder — only .yaml and .yml are listed."
              : "Nothing here. Contract files are YAML; other file types are not listed."}
          </p>
        )}
      </div>

      {listing?.truncated && (
        <p className="hint-inline">
          Listing truncated — this directory has more entries than are shown.
        </p>
      )}
    </div>
  );
}
