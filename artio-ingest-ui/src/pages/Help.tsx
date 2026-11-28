/** How to use it, and the questions people actually arrive with.
 *
 * The answers are written from what the product does, not from what it ought
 * to do — several of these exist because somebody hit the thing described and
 * had nowhere to look it up.
 */
const FAQS: { q: string; a: React.ReactNode }[] = [
  {
    q: "I chose a source and pressed Read schema, and nothing happened.",
    a: (
      <p>
        Press it again and read what it says. The button stays live even when
        it cannot act, and it answers with the one thing still missing — a
        source type, a copybook, the file it reads, a connection. It names the
        next thing rather than all of them, so pressing it twice walks you
        forward.
      </p>
    ),
  },
  {
    q: "Why is vault-token greyed out on a column?",
    a: (
      <>
        <p>
          Two things gate it. The column has to be classified <code>pci</code>{" "}
          — the vault mints surrogates for card numbers and rejects anything
          else — and this installation needs a licensed vault.
        </p>
        <p>
          Set <code>ARTIO_VAULT_URI</code> and <code>ARTIO_VAULT_LICENCE</code>{" "}
          in the environment the API runs in and restart it. Without a licence
          the contract can still be authored: the column is written as{" "}
          <code>fpe</code> with the downgrade recorded in the file, including
          who acknowledged it and when.
        </p>
      </>
    ),
  },
  {
    q: "What is the difference between fpe and vault-token?",
    a: (
      <>
        <p>
          <strong>fpe</strong> encrypts the value in place, preserving its
          format: a sixteen-digit card number becomes a different sixteen-digit
          number. Nothing else has to exist for it to work, and the original is
          recoverable with the key.
        </p>
        <p>
          <strong>vault-token</strong> replaces the value with a surrogate that
          means nothing on its own; the mapping lives in the vault. Stronger,
          and it carries an operational obligation — the vault has to be backed
          up and recoverable, because a lost mapping is a lost value.
        </p>
      </>
    ),
  },
  {
    q: "My mainframe file is EBCDIC. Is that fixed or variable?",
    a: (
      <>
        <p>
          Either. Encoding and framing are separate questions and the tool asks
          them separately. <strong>Encoding</strong> is how bytes become
          characters — EBCDIC with a code page, or ASCII.{" "}
          <strong>Record format</strong> is how the file says where one record
          ends: fixed-length, RDW for variable-length records, or BDW for
          blocked ones.
        </p>
        <p>
          If you are not sure, choose one and read the schema: the file is
          sniffed first and you are told when its framing does not look like
          what was declared. That check exists because a blocked file read as
          RDW returned 158 rows out of 1000 without complaining.
        </p>
      </>
    ),
  },
  {
    q: "What do I put in a connection, and what is env-missing?",
    a: (
      <p>
        A connection names a database, not a table — many pipelines share one.
        Its DSN is not stored: the connection names an environment variable
        that holds it, and <code>env-missing</code> means that variable is not
        set in the environment the API runs in. Set it and restart the API.
        The same rule covers every credential in the product.
      </p>
    ),
  },
  {
    q: "Where does the contract actually go?",
    a: (
      <>
        <p>
          <strong>Validate and save</strong> renders it, runs the engine's own
          validator over it, and — if it validates — writes the file to a
          folder you choose once and it remembers. An invalid contract is not
          written.
        </p>
        <p>
          From there, <strong>Open a pull request</strong> or{" "}
          <strong>Push</strong> sends it to the repository configured under
          Git remote. That is the copy anything else deploys from.
        </p>
      </>
    ),
  },
  {
    q: "The paths are right on my machine but wrong once deployed.",
    a: (
      <p>
        Add environments on the Contract page. Every environment inherits the
        development paths unless you give it its own, so the common case needs
        nothing, and an environment nobody listed still runs — it inherits, and
        the contract records that it did rather than failing at deploy time.
      </p>
    ),
  },
  {
    q: "Can one pipeline write to more than one place?",
    a: (
      <p>
        Yes. Add locations under the destination and the output is written to
        all of them in the same pass. It fails closed: if any one of them
        cannot be written, the run fails rather than leaving you with a partial
        set of copies that look complete.
      </p>
    ),
  },
  {
    q: "Which flow should I choose?",
    a: (
      <p>
        <code>direct-ingest</code>, unless you already know why not. The
        platform runs where the data is, writes Parquet at the destination
        prefix and commits it by reference — no cluster, nothing deployed next
        to the warehouse. The staged flows reach the same place through an
        extra copy and are kept because existing contracts name them.
      </p>
    ),
  },
  {
    q: "Does anything I do here leave this machine?",
    a: (
      <p>
        Reading a source connects to that source. Publishing connects to the
        git host you configured. Classification, sampling and rendering happen
        locally, and no credential is stored anywhere by this tool. See About
        for the full statement.
      </p>
    ),
  },
  {
    q: "What is a draft, and what happens if I delete one?",
    a: (
      <p>
        A draft is the work in progress behind a contract, kept in{" "}
        <code>~/.artio</code> on this machine. Deleting one removes the
        authoring state — including an accepted classification — and touches
        nothing that has already been written or deployed. Contracts on disk
        and in repositories are unaffected.
      </p>
    ),
  },
];

export function HelpPage() {
  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Help</h2>
          <p>How a pipeline gets authored, and the questions that come up.</p>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">The work</span>
            <h3>Four pages, not four steps</h3>
            <p>
              Come back to any of them at any time. The order below is the
              first pass, not a wizard.
            </p>
          </div>
        </header>
        <div className="panel-body prose">
          <ol className="steps">
            <li>
              <strong>Name it.</strong> A new pipeline starts nameless with the
              cursor in the title. The name is the file the contract is
              committed under, so it is worth a moment — nothing else will run
              until it has one.
            </li>
            <li>
              <strong>Source.</strong> Say what it reads: a table or query on a
              connection, a file, or a stream topic. Files need enough to be
              decoded — a copybook, or a column layout, and for mainframe data
              an encoding and a record format. Then <strong>Read schema</strong>,
              which reads the columns from the source rather than asking you to
              type them, and takes you to Classify.
            </li>
            <li>
              <strong>Classify.</strong> Every column is examined and proposed
              with a class and a reason. Accept, change, or overrule. A column
              holding personal data that you leave in the clear is warned about
              here, while the decision is being made.
            </li>
            <li>
              <strong>Contract.</strong> Where the result lands, what happens
              when the source schema drifts, the quality gates, and the
              environments this will be deployed to. Then{" "}
              <strong>Validate and save</strong>, which refuses to write an
              invalid one.
            </li>
            <li>
              <strong>Publish.</strong> With a Git remote configured, the same
              step can open a pull request or push the contract to the
              repository your deployments read from.
            </li>
          </ol>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Sources</span>
            <h3>What it can read</h3>
          </div>
        </header>
        <div className="panel-body prose">
          <ul>
            <li>
              <strong>Databases.</strong> PostgreSQL, MySQL, MariaDB, SQL
              Server, Oracle, Db2, Sybase and SQLite — a whole table, or a
              query.
            </li>
            <li>
              <strong>Files.</strong> CSV, JSONL, Parquet, Avro, COBOL copybook
              records, and fixed-width layouts. Copybook and fixed sources also
              carry an encoding (EBCDIC with a code page, or ASCII) and a
              record format.
            </li>
            <li>
              <strong>Streams.</strong> Kafka, as a bounded window of a topic —
              a run reads a defined slice rather than following the topic
              forever.
            </li>
          </ul>
        </div>
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Questions</span>
            <h3>Frequently asked</h3>
            <p>Answers open where you are; nothing takes you off this page.</p>
          </div>
        </header>
        <div className="panel-body">
          {FAQS.map((f) => (
            <details className="disclosure question" key={f.q}>
              <summary>{f.q}</summary>
              <div className="prose" style={{ marginTop: 8 }}>{f.a}</div>
            </details>
          ))}
        </div>
      </div>
    </div>
  );
}
