import { useEffect, useState } from "react";
import { api, type Remote } from "./../api";
import { PathField } from "./PathField";

/** Where contracts are published, and where the token already lives.
 *
 * There is no box to paste a token into. This points at one — an environment
 * variable, the way a database connection names its DSN variable, or a file on
 * this machine, which is where a token usually already is. The API reads it at
 * the moment it publishes and keeps nothing. A token typed into a form ends up
 * in a JSON file under somebody's home directory, and that is a credential
 * nobody remembers leaving there.
 */
export function RemotePanel({
  remote, onSaved, onClose, canManage = true,
}: {
  remote: Remote | null;
  onSaved: (r: Remote) => void;
  /** Absent when this is the page rather than something opened over one. */
  onClose?: () => void;
  /** False when the signed-in person is not in the admin group.
   *
   * Where published pipelines are committed is a setting for the whole
   * installation, so the server restricts changing it. Authors still see
   * where their publishes go, because knowing that is part of publishing —
   * they get the summary below instead of the form. */
  canManage?: boolean;
}) {
  const [form, setForm] = useState({
    provider: "github" as "github" | "bitbucket",
    repo: "", branch: "main", directory: "contracts",
    token_env: "GITHUB_TOKEN", token_file: "", username: "",
    api_base: "",
  });
  const [busy, setBusy] = useState(false);
  const [saved, setSaved] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!remote?.configured) return;
    setForm({
      provider: remote.provider ?? "github",
      repo: remote.repo ?? "",
      branch: remote.branch ?? "main",
      directory: remote.directory ?? "contracts",
      token_env: remote.token_env ?? "GITHUB_TOKEN",
      token_file: remote.token_file ?? "",
      username: remote.username ?? "",
      api_base: remote.api_base ?? "",
    });
  }, [remote]);

  const set = (patch: Partial<typeof form>) => setForm((f) => ({ ...f, ...patch }));

  // The default variable name should follow the host, but not over a name
  // somebody has already changed.
  function pickProvider(provider: "github" | "bitbucket") {
    const wasDefault = form.token_env === "GITHUB_TOKEN"
      || form.token_env === "BITBUCKET_TOKEN" || !form.token_env;
    set({
      provider,
      ...(wasDefault
        ? { token_env: provider === "github" ? "GITHUB_TOKEN" : "BITBUCKET_TOKEN" }
        : {}),
    });
  }

  async function save() {
    setBusy(true);
    setError(null);
    try {
      onSaved(await api.saveRemote(form));
      if (onClose) onClose();
      else { setSaved(true); setTimeout(() => setSaved(false), 2000); }
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  async function forget() {
    if (!confirm("Forget the publishing target? Contracts can still be "
      + "written to a folder.")) return;
    try {
      await api.forgetRemote();
      onSaved({ configured: false });
      onClose?.();
    } catch (e) { setError(e instanceof Error ? e.message : String(e)); }
  }

  const missing = remote?.configured && remote.credential === "env-missing";

  return (
    <div className="panel">
      <header>
        <div>
          <span className="eyebrow">Publishing</span>
          <h3>Git remote</h3>
          <p>
            Where “Validate and save” can also send the contract, as a commit
            or a pull request.
          </p>
        </div>
        {onClose && (
          <button className="secondary-button" onClick={onClose}>Close</button>
        )}
      </header>
      <div className="panel-body">
        {!canManage && (
          <>
            <p className="inline-notice" style={{ marginTop: 0 }}>
              An administrator sets the git remote for this installation. Your
              pipelines publish to whatever is configured here.
            </p>
            <dl className="summary-list">
              <dt>Repository</dt>
              <dd>{remote?.configured ? remote.repo : "not configured"}</dd>
              {remote?.configured && (
                <>
                  <dt>Branch</dt>
                  <dd>{remote.branch}</dd>
                  <dt>Directory</dt>
                  <dd>{remote.directory}</dd>
                </>
              )}
            </dl>
          </>
        )}
        {canManage && error && (
          <p className="form-error" style={{ marginTop: 0 }}>{error}</p>
        )}
        {missing && (
          <p className="inline-notice" style={{ marginTop: 0 }}>
            {remote?.credential_note || "The token cannot be read"} on the
            machine the API runs on, so publishing will refuse.
          </p>
        )}
        {canManage && (
          <>
        <div className="form-grid">
          <label>
            Host
            <select
              aria-label="Host"
              value={form.provider}
              onChange={(e) => pickProvider(e.target.value as "github" | "bitbucket")}
            >
              <option value="github">github</option>
              <option value="bitbucket">bitbucket</option>
            </select>
            <small>
              Which REST API to publish through. Server installations keep the
              same choice and set a base URL below.
            </small>
          </label>
          <label>
            Repository
            <input
              className="text"
              aria-label="Repository"
              placeholder={form.provider === "github"
                ? "owner/name" : "workspace/repo"}
              value={form.repo}
              onChange={(e) => set({ repo: e.target.value })}
            />
            <small>Two parts, separated by a slash.</small>
          </label>
          <label>
            Branch
            <input
              className="text"
              aria-label="Branch"
              placeholder="main"
              value={form.branch}
              onChange={(e) => set({ branch: e.target.value })}
            />
            <small>
              What a push commits to, and what a pull request is opened
              against.
            </small>
          </label>
          <label>
            Folder in the repository
            <input
              className="text"
              aria-label="Folder in the repository"
              placeholder="contracts"
              value={form.directory}
              onChange={(e) => set({ directory: e.target.value })}
            />
            <small>The contract lands here as its own name, with .yaml.</small>
          </label>
          {/* Two ways to point at it, and neither of them is a box to paste a
              token into. Whatever is entered here is a location; the token
              itself is read at the moment it is used and stored nowhere. */}
          <label>
            Token variable
            <input
              className="text"
              aria-label="Token variable"
              placeholder="GITHUB_TOKEN"
              value={form.token_env}
              onChange={(e) => set({ token_env: e.target.value })}
            />
            <small>
              The name of an environment variable, not the token. Used first
              when it is set.
            </small>
          </label>
          <PathField
            label="or token file"
            kind="file"
            prompt="Choose the file holding the access token"
            placeholder="~/.config/gh/token"
            value={form.token_file}
            onChange={(v) => set({ token_file: v ?? "" })}
          />
          {form.provider === "bitbucket" && (
            <label>
              Username
              <input
                className="text"
                aria-label="Username"
              placeholder="for an app password"
                value={form.username}
                onChange={(e) => set({ username: e.target.value })}
              />
              <small>
                Bitbucket app passwords authenticate as a user. Leave empty for
                a workspace access token.
              </small>
            </label>
          )}
          <label>
            API base
            <input
              className="text"
              aria-label="API base"
              placeholder="only for Enterprise or Server"
              value={form.api_base}
              onChange={(e) => set({ api_base: e.target.value })}
            />
            <small>Empty means the public host.</small>
          </label>
        </div>
        <div className="inline-actions" style={{ marginTop: 14 }}>
          <button className="primary-button" onClick={save} disabled={busy}>
            {busy ? "Saving…" : saved ? "Saved" : "Save remote"}
          </button>
          {remote?.configured && (
            <button className="link-button link-danger" onClick={forget}>
              Forget this remote
            </button>
          )}
        </div>
          </>
        )}
      </div>
    </div>
  );
}
