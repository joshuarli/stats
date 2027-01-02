##! Analyze a native JSONL soak capture without overwriting prior evidence.
use native_analysis

if args.len() != 3 or args[1] != "--output" {
  eprint "usage: analyze-native-soak.xsh INPUT --output REPORT"
  exit 2
}
let raw = Path(args[0]).read_bytes()?
let records = [json.decode(line)?.require(Map[Any])? for line in raw.utf8()?.lines()]
let result = native_analysis.analyze(records)?.set("inputSha256", raw.sha256().hex())
Path(args[2]).write_new(json.encode(result)? + "\n")?
print (json.encode({state: result.get("state")?, causes: result.get("causes")?, samples: result.get("samples") ?? null})?)
