/** What this tool is, and what it does with what you give it.
 *
 * Every claim here is one the product actually keeps, and each is checked
 * somewhere: the credential rules by the store tests, the single-stream rule
 * by snook-run itself. A page of reassurance that drifts from the code is
 * worse than no page, so it says few things and says them exactly.
 */
export function AboutPanel({ version, onClose }: {
  version: string;
  onClose: () => void;
}) {
  return (
    <div className="panel">
      <header>
        <div>
          <span className="eyebrow">About</span>
          <h3>Snook™ contract authoring</h3>
          <p>Version {version} · part of the XogtaTech data platform.</p>
        </div>
        <button className="secondary-button" onClick={onClose}>Close</button>
      </header>
      <div className="panel-body about">
        <section>
          <h4>What it does</h4>
          <p>
            It writes contracts. A contract is one YAML file describing what a
            pipeline reads, which columns hold personal data and what is done
            about them, where the result lands, and what has to be true for the
            run to be allowed. It is the whole pipeline, in a file you can read,
            review, and commit.
          </p>
          <p>
            It does not run anything. <code>snook-run</code> executes the
            contract, on whatever machine or schedule you deploy it to. This
            tool is where the contract is written and agreed.
          </p>
        </section>

        <section>
          <h4>What it holds</h4>
          <ul>
            <li>
              <strong>No credential is stored.</strong> A database connection
              names the environment variable holding its DSN. Publishing points
              at a token — a variable, or a file on this machine. Both are read
              at the moment they are used and kept nowhere.
            </li>
            <li>
              <strong>No cardholder data is written by the pipeline it
              authors.</strong> Extraction, encryption and tokenization are one
              stream: cleartext primary account numbers are never landed on
              disk between them.
            </li>
            <li>
              <strong>Classification runs here.</strong> Sample values are read
              to work out what a column holds, on the machine this API runs on.
            </li>
            <li>
              <strong>Drafts are yours.</strong> Work in progress lives in{" "}
              <code>~/.snook</code>; finished contracts go wherever you write
              or publish them.
            </li>
          </ul>
        </section>

        <section>
          <h4>Notices</h4>
          <p className="fine">
            Snook™ and XogtaTech™ are trademarks of XogtaTech.
            {" "}© 2026 XogtaTech. All rights reserved.
          </p>
          <p className="fine">
            This product includes gomainframe, an independent clean-room Go
            implementation of COBOL copybook, EBCDIC and mainframe numeric
            decoding, distributed under the Apache License 2.0. Third-party
            components and their licences are listed in
            {" "}<code>THIRD_PARTY_NOTICES.md</code> in the platform
            repository.
          </p>
        </section>
      </div>
    </div>
  );
}
