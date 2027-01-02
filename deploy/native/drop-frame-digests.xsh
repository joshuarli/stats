#!/usr/bin/env xsh
##! Drop frame-digest triggers and tables from every observation store.
##! Requires an xsh runtime with embedded SQLite, on PATH inside the guest.

type Report = {store: Str, dropped: List[Str]}

const USAGE = "usage: STATS_DATA_DIR=DIR xsh drop-frame-digests.xsh"
const STATEMENTS = [
  "DROP TRIGGER IF EXISTS observe_frame_digest_insert",
  "DROP TRIGGER IF EXISTS observe_frame_digest_delete",
  "DROP TABLE IF EXISTS observe_frame_digests",
]
const PRESENT = "SELECT name FROM sqlite_master WHERE name IN ('observe_frame_digest_insert', 'observe_frame_digest_delete', 'observe_frame_digests') ORDER BY name"

proc stores(data_dir: Path) -> Result[List[Path], Error] {
  let installation = data_dir / "stats.sqlite"
  let observed = data_dir / "stats.sqlite.observe"
  var found: List[Path] = []
  if installation.exists()? {
    found += [installation]
  }
  if observed.exists()? {
    var names: List[Str] = []
    for entry in fs.children(observed)? {
      if entry.name.ends_with(".sqlite") {
        names += [entry.name]
      }
    }
    names = names |> sort()
    for name in names {
      found += [observed / name]
    }
  }
  Ok(found)
}

proc main() -> Result[Int, Error] {
  let data_dir_text = env.get_or("STATS_DATA_DIR", "")?
  if data_dir_text == "" or args.len() > 0 {
    eprint $USAGE
    return 2
  }
  let data_dir = Path(data_dir_text)
  let paths = stores(data_dir)?
  var opened: List[SqliteDb] = []
  defer {
    for db in opened {
      if db.in_transaction() ?? false {
        let _ = db.rollback()
      }
      let _ = db.close()
    }
  }
  for path in paths {
    let db = sqlite.open(path, busy_timeout: 0ms)?
    opened += [db]
    let locked = match sqlite.rows(db, "PRAGMA locking_mode = EXCLUSIVE") {
      Ok(_) => match db.begin(mode: .Immediate) {
        Ok(_) => true
        Err(_) => false
      }
      Err(_) => false
    }
    if !locked {
      eprint f"drop-frame-digests: {path.display()} is in use; stop the server first"
      return 2
    }
  }
  var reports: List[Report] = []
  for index in range(opened.len()) {
    let db = opened[index]
    let rows = sqlite.rows(db, PRESENT)?
    var dropped: List[Str] = []
    for row in rows {
      dropped += [row.get("name")?.require(Str)?]
    }
    for statement in STATEMENTS {
      let _ = db.execute(statement)?
    }
    reports += [Report(store: paths[index].display(), dropped: dropped)]
  }
  for db in opened {
    db.commit()?
  }
  for report in reports {
    print (json.encode({event: "frame_digests_dropped", store: report.store, dropped: report.dropped}, field_order: ["event", "store", "dropped"])?)
  }
  Ok(0)
}

match main() {
  Ok(code) => exit code
  Err(error) => {
    eprint f"drop-frame-digests: {error.message}"
    exit 1
  }
}
