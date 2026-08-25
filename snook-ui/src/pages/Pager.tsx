import { useEffect, useState } from "react";

/** Paging for the long tables, and the state behind it.
 *
 * A real installation has hundreds of pipelines. The list showed the first 50
 * and said the rest were not shown, which is true but useless: the one you
 * want is almost always the one you touched last, and it was somewhere in the
 * 231 that were not there. Ten of the most recent, and a way to walk the rest.
 */
export const PAGE_SIZES = [10, 25, 50];

export function usePaging(total: number, resetOn: string) {
  const [size, setSize] = useState(PAGE_SIZES[0]);
  const [page, setPage] = useState(1);

  // Filtering to four rows while standing on page 12 shows an empty table and
  // reads as "nothing matches". Both of these send you back to the top.
  useEffect(() => { setPage(1); }, [resetOn, size]);

  const pages = Math.max(1, Math.ceil(total / size));
  const current = Math.min(page, pages);          // a delete can shorten it
  const from = (current - 1) * size;
  return { size, setSize, page: current, setPage, pages, from, to: from + size };
}

/** 1 … 7 8 9 … 29, so the control does not grow with the list. */
function numbers(page: number, pages: number): (number | "gap")[] {
  if (pages <= 7) return Array.from({ length: pages }, (_, i) => i + 1);
  const lo = Math.max(2, page - 1);
  const hi = Math.min(pages - 1, page + 1);
  const out: (number | "gap")[] = [1];
  if (lo > 2) out.push("gap");
  for (let i = lo; i <= hi; i++) out.push(i);
  if (hi < pages - 1) out.push("gap");
  out.push(pages);
  return out;
}

export function Pager({
  total, size, setSize, page, pages, setPage, unit,
}: {
  total: number;
  size: number;
  setSize: (n: number) => void;
  page: number;
  pages: number;
  setPage: (n: number) => void;
  unit: string;
}) {
  if (total === 0) return null;
  const first = (page - 1) * size + 1;
  const last = Math.min(total, page * size);

  return (
    <div className="pager">
      <span className="pager-count">
        {first}–{last} of {total} {unit}
      </span>

      {pages > 1 && (
        <div className="pager-pages">
          <button aria-label="Previous page" disabled={page === 1}
                  onClick={() => setPage(page - 1)}>‹</button>
          {numbers(page, pages).map((n, i) =>
            n === "gap"
              ? <span className="pager-gap" key={`gap-${i}`}>…</span>
              : <button
                  key={n}
                  aria-label={`Page ${n}`}
                  aria-current={n === page ? "page" : undefined}
                  onClick={() => setPage(n)}
                >
                  {n}
                </button>,
          )}
          <button aria-label="Next page" disabled={page === pages}
                  onClick={() => setPage(page + 1)}>›</button>
        </div>
      )}

      <label className="pager-size">
        Per page
        <select value={size} onChange={(e) => setSize(Number(e.target.value))}>
          {PAGE_SIZES.map((n) => <option key={n} value={n}>{n}</option>)}
        </select>
      </label>
    </div>
  );
}
