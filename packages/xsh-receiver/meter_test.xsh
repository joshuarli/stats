use meter

test statement_counts_include_trigger_writes_and_rollback {
  with db = sqlite.memory()? {
    with tally = sqlite.memory()? {
      meter.initialize(tally)
      let _ = db.execute("CREATE TABLE item (id INTEGER PRIMARY KEY)")?
      let _ = db.execute("CREATE TABLE audit (id INTEGER)")?
      let _ = db.execute("CREATE TRIGGER audit_item AFTER INSERT ON item BEGIN INSERT INTO audit VALUES (NEW.id); END")?
      db.begin()
      let _ = meter.execute(db, tally, "INSERT INTO item VALUES (?)", [1])?
      let got = meter.rows(db, tally, "SELECT id FROM item", [])?
      assert got.len() == 1
      assert meter.execute(db, tally, "INSERT INTO item VALUES (?)", [1]) is Err(_)
      db.rollback()
      assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 2, statements: 3)
      assert sqlite.rows(db, "SELECT id FROM item")?.is_empty()
      let _ = meter.execute(db, tally, "INSERT INTO item VALUES (?)", [2])?
      assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 4, statements: 4)
    }
  }
}
