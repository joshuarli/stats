# Synthetic SQLite control

From the repository root, run the receiver checks with the pinned XSH and Node
runtimes:

```sh
xsht test packages/xsh-receiver
```

`fixture.xsh` owns fixture selection, disk snapshots, acknowledgments and replay
comparisons. `node_control.xsh` calls the production Node schema, encoder,
`InstallationCore`, history and sample readers, and delta function as an
independent control. It accepts only private scratch directories below
`.work/tmp`, a private fixed synthetic token, and exclusively created databases.
The controls never read production databases or send network requests.

The minimal, partial-acceptance, Linux, system facts and extended corpus cases
check both writers, duplicate acknowledgments and committed rows. Linux replay
also checks production latest-sample groups, stored delta and summary history.
The accounting test compares status, body, operations and every database table.
The rollback and restart tests cover injected failure and synthetic interrupted
transactions; they do not claim to interrupt the production ingest function.
