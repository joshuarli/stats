##! Per-service observation stores kept beside the installation database.
use observe_schema
use observe_store
use runtime

const SLUG = rx"\A[a-z][a-z0-9-]{0,31}\z"
const MAINTENANCE_MS = 3600000
const MINIMUM_WAIT_MS = 1000

type Store = {name: Str, path: Path}
## What a drain removed from one store.
export type Drained = {service: Str, passes: Int, deleted: Int, evicted: Int}

## Directory holding every service's observation store.
export pure directory(database: Path) -> Path { fp"{database}.observe" }

proc stores(root: Path) -> Result[List[Store], Error] {
  let found: List[Store] = collect {
    for entry in fs.children(root)? |> sort-by .name {
      continue unless entry.name.ends_with(".sqlite")
      let name = entry.name[..entry.name.count_chars() - 7]
      if SLUG.matches(name) { yield Store(name:, path: entry.path) }
    }
  }
  Ok(found)
}

proc configure(path: Path) -> Result[SqliteDb, Error] {
  let db = sqlite.open(path, mode: .Create, busy_timeout: 1s)?
  let _ = db.execute("PRAGMA synchronous = FULL")?
  Ok(db)
}

proc initialize(db: SqliteDb) -> Result[Unit, Error] {
  let journal = db.query("PRAGMA journal_mode = WAL")?
  fail "SQLite could not enable WAL" unless journal.rows.len() == 1 and journal.rows[0][0] == "wal"
  observe_schema.initialize_store(db)
}

## Create the store directory and upgrade every existing store.
export proc prepare(root: Path) -> Result[Unit, Error] {
  root.mkdir(parents: true)?
  root.chmod(0o700)?
  for store in stores(root)? {
    with db = configure(store.path)? { initialize(db)? }
  }
}

## Open one registered service's store, creating it on first use.
export proc open(root: Path, service: Str) -> Result[SqliteDb, Error] {
  fail "invalid observation service" unless SLUG.matches(service)
  let db = configure(root / f"{service}.sqlite")?
  if !observe_schema.has_table(db, "observe_external_retention")? {
    # Changing the journal mode does not wait for other connections, so first use is serialized.
    with _guard = fs.lock(root)? { initialize(db)? }
  }
  Ok(db)
}

proc log_failure(event: Str, service: Str, problem: Error) {
  eprint --flush f"""{{"event":"{event}","service":"{service}","message":{json.encode(problem.message) ?? "null"}}}"""
}

proc maintain_store(store: Store, now_ms: Int) -> Result[Int?, Error] {
  with db = configure(store.path)? {
    let cleaned = observe_store.cleanup(db, now_ms)?
    observe_store.next_cleanup_at(db, now_ms, cleaned)?
  }?
}

## Run one cleanup pass per store and return when the next is due; a failing store never stops the others.
export proc maintain(root: Path, now_ms: Int) -> Result[Int, Error] {
  var next = now_ms + MAINTENANCE_MS
  for store in stores(root)? {
    match maintain_store(store, now_ms) {
      Ok(due) => { if let at = due { if at < next { next = at } } }
      Err(problem) => { log_failure("observe_cleanup_failed", store.name, problem) }
    }
  }
  Ok(if next < now_ms + MINIMUM_WAIT_MS { now_ms + MINIMUM_WAIT_MS } else { next })
}

## Remove every expired or evicted row from every store.
export proc drain(root: Path, now_ms: Int) -> Result[List[Drained], Error] {
  let drained: List[Drained] = collect {
    for store in stores(root)? {
      with db = configure(store.path)? {
        initialize(db)?
        var total = Drained(service: store.name, passes: 0, deleted: 0, evicted: 0)
        var more = true
        while more {
          let pass = observe_store.cleanup(db, now_ms)?
          total = {...total, passes: total.passes + 1, deleted: total.deleted + pass.deleted, evicted: total.evicted + pass.evicted}
          more = pass.more
        }
        yield total
      }
    }
  }
  Ok(drained)
}

## Database entries for the runtime snapshot.
export proc entries(root: Path) -> Result[List[runtime.SqliteState], Error] {
  Ok([runtime.sqlite_entry(f"observe:{store.name}", store.path, 0, 0, 0, 0, 0, null, null) for store in stores(root)?])
}
