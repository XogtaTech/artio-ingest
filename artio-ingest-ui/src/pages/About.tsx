/** What this tool is, on its own page.
 *
 * It was a panel that opened on top of whatever was being authored, which put
 * reading material in the middle of work. It is reading material: it belongs
 * somewhere you go, not somewhere that arrives.
 *
 * Every claim about what the product holds is one the code keeps and the
 * checks assert. A page of reassurance that drifts from the behaviour is worse
 * than no page at all.
 */
export function AboutPage({ version }: { version: string }) {
  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>About Artio Ingest™</h2>
          <p>
            Contract authoring for the XogtaTech data platform. Version
            {" "}{version}.
          </p>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">What it is</span>
            <h3>A contract, written once, run anywhere</h3>
          </div>
        </header>
        <div className="panel-body prose">
          <p>
            A contract is one YAML file that describes a whole pipeline: what
            it reads, what the data looks like, which columns hold personal
            data and what is done about them, where the result lands, and what
            has to be true for the run to be allowed. Nothing about the
            pipeline lives outside it.
          </p>
          <p>
            That is the point of the file. A pipeline defined by a contract can
            be read by somebody who did not write it, reviewed before it runs,
            committed to version control, and deployed to an environment that
            has never seen this tool. A pipeline defined by clicking through a
            product cannot.
          </p>
          <p>
            <strong>This tool does not run anything.</strong>{" "}
            <code>artio-run</code> executes the contract, on whatever machine
            and schedule you deploy it to. What is authored here is the
            agreement; the platform below carries it out.
          </p>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">The blocks</span>
            <h3>What a contract says</h3>
            <p>Authored across the three pages, written as one file.</p>
          </div>
        </header>
        <div className="table-scroll">
          <table>
            <thead>
              <tr><th>Block</th><th>What it settles</th><th>Authored on</th></tr>
            </thead>
            <tbody>
              {[
                ["source", "What the pipeline reads: a database table or query, a file and how to decode it, or a stream topic.", "Source"],
                ["schema", "The columns and their types, read from the source rather than typed in.", "Source"],
                ["tokenization", "Which columns hold personal data, the class, and what is done about each one.", "Classify"],
                ["policy", "What happens when the source schema changes under a running pipeline.", "Contract"],
                ["dq", "The gates a run has to pass before its output is allowed to land.", "Contract"],
                ["destination", "Where the result goes, in what format, and how it is committed.", "Contract"],
                ["transfer", "The hop to object storage, for the staged flows that cross one.", "Contract"],
                ["extract", "How the read is parallelised and where its watermark sits.", "Contract"],
                ["run", "The flow: direct-ingest, or one of the staged routes to the same place.", "Contract"],
              ].map(([block, what, where]) => (
                <tr key={block}>
                  <td><strong className="mono">{block}</strong></td>
                  <td>{what}</td>
                  <td>{where}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Handling</span>
            <h3>What it holds, and what it refuses to</h3>
            <p>
              The questions anybody moving card data asks first, answered
              plainly.
            </p>
          </div>
        </header>
        <div className="panel-body prose">
          <ul>
            <li>
              <strong>No credential is stored.</strong> A database connection
              names the environment variable holding its DSN. Publishing points
              at a token — a variable, or a file on this machine. Both are read
              at the moment they are used and kept nowhere. Nothing in this
              product has a box to paste a secret into.
            </li>
            <li>
              <strong>No cleartext card number is landed.</strong> In the
              pipelines this tool authors, extraction, encryption and
              tokenization are a single stream. Primary account numbers are
              never written to disk in the clear between them, so there is no
              intermediate file to protect, find, or forget.
            </li>
            <li>
              <strong>Classification runs here.</strong> Sample values are read
              to work out what a column holds. That happens on the machine this
              API runs on; no sample is sent anywhere to be classified.
            </li>
            <li>
              <strong>In the clear is a decision, not a default.</strong> A
              column classified as personal data and left unprotected is
              warned about while it is being classified, not at the end when
              the contract refuses.
            </li>
            <li>
              <strong>An invalid contract is not written.</strong> Not to a
              folder, not to a repository. A file that <code>artio-run</code>{" "}
              will refuse looks like a finished pipeline and fails at the
              moment somebody depends on it.
            </li>
            <li>
              <strong>Drafts are yours.</strong> Work in progress lives in{" "}
              <code>~/.artio</code> on this machine. Finished contracts go
              wherever you write or publish them.
            </li>
          </ul>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">The platform</span>
            <h3>What runs the contract</h3>
            <p>All Go, no JVM. Named here so the contract's terms make sense.</p>
          </div>
        </header>
        <div className="table-scroll">
          <table>
            <thead><tr><th>Tool</th><th>Role</th></tr></thead>
            <tbody>
              {[
                ["artio-run", "Executes one contract: drift and quality gates, governance evidence, lineage events."],
                ["artio-extract", "Reads the source — mainframe unload files, SQL databases, bounded Kafka windows."],
                ["artio-decode", "Copybook and EBCDIC records to Arrow and Parquet, via gomainframe."],
                ["artio-ship", "The transfer to object storage, for the flows that cross one."],
                ["artio-load", "Iceberg: append by reference, or atomic upsert."],
              ].map(([tool, role]) => (
                <tr key={tool}>
                  <td><strong className="mono">{tool}</strong></td>
                  <td>{role}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Notices</span>
            <h3>Trademark and licences</h3>
          </div>
        </header>
        <div className="panel-body prose">
          <p className="fine">
            Artio Ingest™ and XogtaTech™ are trademarks of XogtaTech.
            {" "}© 2026 XogtaTech. All rights reserved.
          </p>
          <p className="fine">
            This product includes gomainframe, an independent clean-room Go
            implementation of COBOL copybook, EBCDIC and mainframe numeric
            decoding, distributed under the Apache License 2.0. Copyright 2026
            XogtaTech.
          </p>
          <p className="fine">
            Third-party components and their licences are listed in{" "}
            <code>THIRD_PARTY_NOTICES.md</code> in the platform repository.
          </p>
        </div>
      </div>
    </div>
  );
}
