import type { Draft, SourceKind } from "./../api";

/** What a source still needs before its schema can be read, or null.
 *
 * Shared because two places ask: the button, wherever it lives, and the hint
 * beside the fields. Two copies of this drifted once already — the button was
 * disabled and nothing said why.
 */
export function missingForSource(
  draft: Draft,
  selected: string,
  kinds: SourceKind[],
): string | null {
  const files = kinds.filter((k) => k.category === "file");
  const streams = kinds.filter((k) => k.category === "stream");
  const readingAFile =
    !!draft.source_format && files.some((k) => k.kind === draft.source_format);
  const readingAStream =
    !!draft.source_format && streams.some((k) => k.kind === draft.source_format);
  const layout = draft.layout ?? [];
  const fields = draft.fields ?? [];

  if (!draft.source_format && !selected) return "a source type";

  if (readingAStream) {
    if (!selected) return "a connection";
    if (!draft.source_table) return "a topic";
    if (!fields.length || fields.some((f) => !f.name)) return "its columns named below";
    return null;
  }

  if (readingAFile) {
    if (draft.source_format === "copybook") return draft.copybook ? null : "a copybook";
    if (draft.source_format === "fixed") return layout.length ? null : "a column layout";
    return draft.source_path ? null : "the file it reads";
  }

  if (!selected) return "a connection";
  if (!(draft.source_table || draft.source_query)) return "a table or a query";
  return null;
}
