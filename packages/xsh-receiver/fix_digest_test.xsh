use schema
use snapshot

test export_manifest_hashes_with_bounded_memory {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = dir / "stats.sqlite"
    with db = sqlite.open(database, mode: .Create)? {
      schema.initialize(db)?
      let _ = db.execute("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 100000) INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) SELECT 'h','b',CAST(i AS TEXT),i,i,i,0,'{}',replace(hex(zeroblob(300)),'0','a') FROM n")?
      let _ = snapshot.set_fence(db, true)?
    }
    let child = dir / "digest_child.xsh"
    let _ = child.write(r"""use snapshot
let database = fp"{args[0]}"
let mode = args[1]
with db = sqlite.open(database, mode: .ReadWrite)? {
  if mode == "plain" {
    let _ = sqlite.rows(db, "SELECT count(*) AS n FROM samples")?
  } else {
    let _ = snapshot.export_manifest(db, "installation", 1793510460000, null)?
  }
}
""")?
    let xsh = process.which("xsh")?
    let plain = process.run(process.command_argv(xsh, ["xsh", child.display(), database.display(), "plain"]))?
    let plain_usage = plain.usage()?
    let big = process.run(process.command_argv(xsh, ["xsh", child.display(), database.display(), "big"]))?
    let big_usage = big.usage()?
    let added = big_usage.max_rss_bytes - plain_usage.max_rss_bytes
    if added > 96 * 1024 * 1024 { test.fail(f"hashing a 70 MB table added {added / 1048576} MB RSS") }
  }
}
