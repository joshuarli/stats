##! Qualification receipt creation, refusals and replay against recorded evidence goldens.
type ReleaseRun = {code: Int, stdout: Str, stderr: Str}

const EVIDENCE_NAMES = ["policy.json", "baseline.manifest.json", "candidate.manifest.json", "workload.json", "ledger.json", "observations.json", "recovery.json"]

proc prepare(work: Path) -> Result[Path, Error] {
  let evidence = work / Path("evidence")
  evidence.mkdir(parents: false)?
  for name in EVIDENCE_NAMES {
    (p"tests/goldens/release_evidence" / Path(name)).copy(to: evidence / Path(name))?
  }
  let decision = json.encode({evaluatedAtMs: 1200, verdict: "pass", reasonCodes: []})?
  (evidence / Path("decision.json")).write(decision)?
  Ok(evidence)
}

proc write_decision(evidence: Path, evaluated: Int, verdict: Str, codes: List[Str]) -> Result[Unit, Error] {
  (evidence / Path("decision.json")).write(json.encode({evaluatedAtMs: evaluated, verdict: verdict, reasonCodes: codes})?)?
  Ok(())
}

proc run_release(arguments: List[Str]) -> Result[ReleaseRun, Error] {
  let result = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "verify", "release", @arguments], accept: [0, 2, 4, 5, 6, 7]))?
  Ok({code: result.status.exit_code()?, stdout: result.stdout as Str, stderr: result.stderr as Str})
}

proc error_of(result: ReleaseRun) -> Result[Map[Any], Error] {
  let envelope = json.decode(result.stdout)?.require(Map[Any])?
  fail "missing error document" unless "error" in envelope
  let error = envelope.get("error")?.require(Map[Any])?
  Ok(error)
}

proc expected_bundle_digest() -> Result[Str, Error] {
  let names = collect {
    for entry in fs.children(p".")? {
      if entry.kind == "file" and entry.name.ends_with(".xsh") { yield entry.name }
    }
  } |> sort()
  var listing = ""
  for name in names {
    let bytes_value = (p"." / Path(name)).read_bytes()?
    listing += bytes_value.sha256().hex() + "  " + name + "\n"
  }
  Ok(bytes.from_text(listing).sha256().hex())
}

test receipt_creation_and_replay {
  with work = fs.tempdir_in(p"../../.work/tmp")? {
    let root = work.host_path()?
    let evidence = prepare(root)?
    let receipt_path = root / Path("receipt.json")
    let created = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", receipt_path.display(), "--json"])?
    assert created.code == 0, created.stderr
    assert receipt_path.exists()?
    let receipt = json.read(receipt_path)?.require(Map[Any])?
    assert receipt.get("schema")?.require(Str)? == "stats-qualification-receipt/1"
    let evaluator = receipt.get("evaluator")?.require(Map[Any])?
    assert evaluator.get("name")?.require(Str)? == "statsctl verify release"
    assert evaluator.get("version")?.require(Str)? == "xsh"
    assert evaluator.get("sha256")?.require(Str)? == expected_bundle_digest()?
    let inputs = receipt.get("inputs")?.require(List[Map[Any]])?
    assert inputs.len() == 8
    let names: List[Str] = [item.get("path")?.require(Str)? for item in inputs]
    assert names == (names |> sort())
    assert names == ((EVIDENCE_NAMES + ["decision.json"]) |> sort())
    for input in inputs {
      let name = input.get("path")?.require(Str)?
      let bytes_value = (evidence / Path(name)).read_bytes()?
      assert input.get("bytes")?.require(Int)? == bytes_value.len()
      assert input.get("sha256")?.require(Str)? == bytes_value.sha256().hex()
    }
    let policy = receipt.get("policy")?.require(Map[Any])?
    assert policy.get("id")?.require(Str)? == "test"
    assert policy.get("sha256")?.require(Str)? == (evidence / Path("policy.json")).read_bytes()?.sha256().hex()
    let workload = receipt.get("workload")?.require(Map[Any])?
    assert workload.get("id")?.require(Str)? == "load"
    assert workload.get("sha256")?.require(Str)? == (evidence / Path("workload.json")).read_bytes()?.sha256().hex()
    let decision = receipt.get("decision")?.require(Map[Any])?
    assert decision.get("verdict")?.require(Str)? == "pass"
    assert decision.get("reasonCodes")?.require(List[Str])? == []
    assert decision.get("evaluatedAtMs")?.require(Int)? == 1200
    let observations = receipt.get("observations")?.require(List[Map[Any]])?
    assert observations.len() == 2
    assert observations[0].get("source")?.require(Str)? == "app"
    assert observations[0].get("producer")?.require(Str)? == "one"
    assert observations[0].get("releaseId")?.require(Str)? == "old"
    assert observations[0].get("windowStartMs")?.require(Int)? == 1000
    assert observations[0].get("windowEndMs")?.require(Int)? == 1100
    assert observations[1].get("releaseId")?.require(Str)? == "new"
    assert receipt.get("createdAtMs")?.require(Int)? > 0
    assert receipt_path.metadata()?.mode.word_and(0o777) == 0o444
    for entry in fs.children(root)? { assert !entry.name.ends_with(".tmp") }
    let replay = run_release(["--evidence", evidence.display(), "--replay", "--json"])?
    assert replay.code == 0, replay.stderr
  }
}

test receipt_refusals_keep_destination_and_evidence_safe {
  with work = fs.tempdir_in(p"../../.work/tmp")? {
    let root = work.host_path()?
    let evidence = prepare(root)?
    let receipt_path = root / Path("receipt.json")
    let first = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", receipt_path.display(), "--json"])?
    assert first.code == 0, first.stderr
    let original = receipt_path.read_text()?

    let duplicate = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", receipt_path.display(), "--json"])?
    assert duplicate.code == 2
    assert (error_of(duplicate)?).get("message")?.require(Str)? == "cannot create --receipt-out; destination must not exist"
    assert receipt_path.read_text()? == original

    let alias = root / Path("alias")
    alias.symlink(to: evidence)?
    let inside = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", (alias / Path("receipt.json")).display(), "--json"])?
    assert inside.code == 2
    assert (error_of(inside)?).get("message")?.require(Str)? == "--receipt-out must be outside the evidence directory"

    write_decision(evidence, 1050, "pass", [])?
    let forged = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", (root / Path("forged.json")).display(), "--json"])?
    assert forged.code == 2
    assert (error_of(forged)?).get("message")?.require(Str)? == "--receipt-out requires a replayable decision.json matching the current verdict"
    assert (root / Path("forged.json")).exists()? == false

    write_decision(evidence, 1200, "pass", [])?
    let unexpected = evidence / Path("unexpected")
    unexpected.write("x")?
    let extra = run_release(["--evidence", evidence.display(), "--replay", "--json"])?
    assert extra.code == 2
    assert (error_of(extra)?).get("message")?.require(Str)? == "unexpected evidence file unexpected"
    unexpected.remove()?

    let prototype = evidence / Path("__proto__")
    prototype.write("x")?
    let prototype_run = run_release(["--evidence", evidence.display(), "--replay", "--json"])?
    assert prototype_run.code == 2
    prototype.remove()?

    (evidence / Path("decision.json")).remove()?
    let missing_decision = run_release(["--evidence", evidence.display(), "--now", "1200", "--receipt-out", (root / Path("missing.json")).display(), "--json"])?
    assert missing_decision.code == 2
    assert (error_of(missing_decision)?).get("message")?.require(Str)? == "--receipt-out requires decision.json"

    let missing_dir = run_release(["--evidence", (root / Path("missing")).display(), "--json"])?
    assert missing_dir.code == 2
    assert (error_of(missing_dir)?).get("message")?.require(Str)?.starts_with("cannot read evidence directory") ?? false
  }
}
