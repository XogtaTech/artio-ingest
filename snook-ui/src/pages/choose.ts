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
 */
export type Chosen =
  | { status: "done"; path: string }
  | { status: "cancelled" }
  | { status: "unavailable" };

export async function chooseLocal(
  kind: "file" | "folder",
  prompt?: string,
): Promise<Chosen> {
  let ticket: string;
  try {
    ticket = (await api.startChoose(kind, prompt)).ticket;
  } catch {
    return { status: "unavailable" };
  }
  for (;;) {
    await new Promise((r) => setTimeout(r, 400));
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
