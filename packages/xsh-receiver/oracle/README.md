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
host request bookkeeping and history versions; replay compares these with the
Node control after each ingest.

For the multi-sample CPU control, use a fresh setup database and run:

```sh
node packages/xsh-receiver/oracle/oracle.ts seed-multi .work/tmp/proof/host.db .work/tmp/proof/token
node packages/xsh-receiver/oracle/oracle.ts history .work/tmp/proof/host.db .work/tmp/proof/token > .work/tmp/proof/expected.history
node packages/xsh-receiver/oracle/oracle.ts replay-multi .work/tmp/proof/host.db .work/tmp/proof/token
```

`seed-multi` uses `partial-acceptance.stb2`: sequences 2 and 4 are accepted,
while 1 and 9007199254740992 are rejected as invalid. Replay checks the exact
partial and duplicate acknowledgments, rows, bookkeeping and history against a
fresh Node control. `history` writes only the binary `range=1h&kind=summary`
frame to stdout for comparison with the native receiver. These checks do not
prove rollback or crash recovery.

The Linux commands encode the complete `linux-normal.json` or
`linux-normal-system.json` source, including every sample group. Each command
checks the encoded bytes against the matching `linux-normal.stb2` or
`linux-normal-system.stb2` golden. `--changed-system` changes only the system
hostname for duplicate replay. The ingest commands check Node's latest sample
and stored counter deltas; replay compares stored rows, host accounting and
summary history against a fresh Node-written control before and after duplicate
ingest.

For a Node-only Linux proof, create a fresh synthetic database for each case:

```sh
node packages/xsh-receiver/oracle/oracle.ts setup .work/tmp/proof/linux.db .work/tmp/proof/token
node packages/xsh-receiver/oracle/oracle.ts linux-frame .work/tmp/proof/linux.db .work/tmp/proof/token > .work/tmp/proof/linux.stb2
cmp .work/tmp/proof/linux.stb2 fixtures/v2/frames/linux-normal.stb2
node packages/xsh-receiver/oracle/oracle.ts linux-ingest .work/tmp/proof/linux.db .work/tmp/proof/token
node packages/xsh-receiver/oracle/oracle.ts linux-replay .work/tmp/proof/linux.db .work/tmp/proof/token
```

The system variant uses the same sequence with `linux-frame --system`,
`linux-ingest --system`, then `linux-replay --changed-system`.
