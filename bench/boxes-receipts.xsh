##! What a receipt for Stats adds to a local boxes command: boxes-receipts.xsh BOXES DIRECTORY ROUNDS
##!
##! Stops and starts one environment in two new data directories below DIRECTORY, one of them with receipts on, in turns.
##! The receipts name an address where nothing listens, so none reaches Stats.

const CONFIGURATION = r"""{"endpoint":"http://127.0.0.1:9","service":"measure","host":"h_00000000000000000000000000000000","token":"unused"}"""

if args.len() != 3 {
  eprint "usage: boxes-receipts.xsh BOXES DIRECTORY ROUNDS"
  exit 2
}
let boxes = Path(args[0])
let directory = Path(args[1])
let rounds = args[2].parse_int()?

proc act(data: Path, words: List[Str]) -> Result[Int, Error] {
  let setting = f"BOXES_DATA={data}"
  let began = time.monotonic()?
  let out = run.capture --text env $setting $boxes @words
  let took = time.monotonic()? - began
  if !out.status.ok { error.fail(f"boxes {words[0]}: {out.stderr}")? }
  Ok(took / 1000)
}

pure ranked(sorted: List[Int], share: Int) -> Int {
  sorted[(sorted.len() * share + 99) / 100 - 1]
}

pure summary(name: Str, unsorted: List[Int]) -> Str {
  let sorted = unsorted |> sort-by { |item| item }
  f"{name}\t{sorted.len()} commands\tp50 {ranked(sorted, 50)} us\tp95 {ranked(sorted, 95)} us\tmax {sorted[-1]} us"
}

let off = directory / "off"
let on = directory / "on"
for data in [off, on] {
  data.mkdir()?
  (data / ".boxes-data").write("")?
}
(on / "stats.json").write(CONFIGURATION, mode: 0o600)?
for data in [off, on] { let _ = act(data, ["new", "measured", "--template", "native"])? }

var without: List[Int] = []
var with_receipts: List[Int] = []
for _ in range(rounds) {
  for command in ["stop", "start"] {
    without += [act(off, [command, "measured"])?]
    with_receipts += [act(on, [command, "measured"])?]
  }
}
print summary("without receipts", without)
print summary("with receipts", with_receipts)
let counted = run.capture --text env f"BOXES_DATA={on}" $boxes receipts ls
print $counted.stdout
