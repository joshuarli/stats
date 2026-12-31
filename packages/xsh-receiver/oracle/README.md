# Synthetic SQLite oracle

Run from the repository root with the Node version in `.node-version`. Use a
private directory under `.work/tmp` and a mode 0600 file containing a synthetic
host token (`nft_` followed by 43 URL-safe characters). The database path must
not exist before setup.

```sh
node packages/xsh-receiver/oracle/oracle.ts setup .work/tmp/proof/host.db .work/tmp/proof/token
node packages/xsh-receiver/oracle/oracle.ts seed .work/tmp/proof/host.db .work/tmp/proof/token
node packages/xsh-receiver/oracle/oracle.ts replay .work/tmp/proof/host.db .work/tmp/proof/token
```

Setup applies the production Node schema and provisions the fixture host. Seed
ingests `fixtures/v2/frames/minimal.stb2` with Node. For the other direction,
replace seed with the candidate ingest into the setup database. Replay compares
the candidate's rows and summary history with a fresh Node-written in-memory
control, then checks the duplicate STA2 bytes and unchanged rows and history.
Both writers must use receive time `1793510460000` ms. Duplicate ingest updates
host request bookkeeping, which is intentionally excluded from row comparison.
This single-sample check does not prove rollup deltas, multi-sample ordering,
rollback or crash recovery.
