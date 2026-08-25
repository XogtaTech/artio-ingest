import { api } from "./../api";

/** Open the operating system's chooser and wait for a person to answer it.
 *
 * Three places asked for a path and all three grew their own copy of this
 * loop, over two names for one endpoint. It is polled rather than awaited: the
 * dialog waits for a person, and a request that waits with it is abandoned by
 * the browser long before the person has decided.
 *
 * "unavailable" is the honest answer when the API is not on this machine —
 * there is no desktop there to open a window on, and the caller offers the
 * in-app browser instead.
 *
 * Two things bound the wait, because a poll with neither runs until the tab
 * closes: `alive` lets a page that has gone away stop asking, and the deadline
 * ends a dialog nobody ever answered. Both were in the handler this replaced
 * and would have been lost in the lifting.
 */
export type Chosen =
  | { status: "done"; path: string }
  | { status: "cancelled" }
  | { status: "unavailable" }
  | { status: "abandoned" };

/** Ten minutes. Long enough to find a folder, short enough that a forgotten
 *  dialog is not still polling at the end of the day. */
export const CHOOSER_DEADLINE_MS = 10 * 60_000;

export async function chooseLocal(
  kind: "file" | "folder",
  prompt?: string,
  alive: () => boolean = () => true,
): Promise<Chosen> {
  let ticket: string;
  try {
    ticket = (await api.startChoose(kind, prompt)).ticket;
  } catch {
    return { status: "unavailable" };
  }

  const started = Date.now();
  for (;;) {
    await new Promise((r) => setTimeout(r, 400));
    if (!alive()) return { status: "abandoned" };
    if (Date.now() - started > CHOOSER_DEADLINE_MS) {
      return { status: "abandoned" };
    }
    let res;
    try {
      res = await api.chooseResult(ticket);
    } catch {
      return { status: "unavailable" };
    }
    if (res.status === "pending") continue;
    if (res.status === "done" && res.path) return { status: "done", path: res.path };
    if (res.status === "unavailable") return { status: "unavailable" };
    return { status: "cancelled" };
  }
}
