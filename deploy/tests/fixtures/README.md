# Deploy test fixtures

`rollback-data/` was recorded once from the reference implementation at base commit
`c7a90118e800b49e734a2f8f01f8dd0faed04749` with Node 26.13.1 and
`--experimental-strip-types`. `.work/tmp/record.mts` (not committed) imported
`cloudflare/src/observe/core/store.ts`, `initializeStore` and `ingestExternal`, created
`stats.sqlite.observe/stats.sqlite` and `stats.sqlite.observe/stuff.sqlite` with two
interval frames each and the frame-digest table plus both triggers, and created the
installation `stats.sqlite` with the `hosts` table.

The XSH tests copy this fixture and never run Node. Expected digest object names come
from the reference `drop-frame-digests.mjs` query ordering:
`observe_frame_digest_delete`, `observe_frame_digest_insert`, `observe_frame_digests`.
