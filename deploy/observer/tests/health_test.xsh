use health

# The incumbent fetch receives only in-memory responses.
const ORACLE = r"""
import {readFileSync} from 'node:fs';
const cases = JSON.parse(readFileSync(process.argv[1], 'utf8'));
process.argv[1] = './deploy/observer/runner-health.xsh';
const {healthCheck} = await import('./deploy/observer/observer.mjs');
const results = [];
for (const c of cases) {
  globalThis.fetch = async () => ({
    status: c.response.status,
    headers: new Headers(c.response.content_type === null ? {} : {'content-type': c.response.content_type}),
    body: c.response.body === null ? null : new ReadableStream({start(controller) {
      const bytes = new TextEncoder().encode(c.response.body);
      const split = Math.floor(bytes.length / 2);
      controller.enqueue(bytes.slice(0, split)); controller.enqueue(bytes.slice(split)); controller.close();
    }})
  });
  results.push(await healthCheck('http://synthetic.invalid/health'));
}
console.log(JSON.stringify(results));
"""

type Case = {response: health.Response, expected: Bool, supported: Bool}

pure example(body: Str?, expected: Bool, status = 200, content_type: Str? = "application/json", supported = true) -> Case {
  Case(health.Response(status:, content_type:, body:), expected:, supported:)
}

pure repeated(value: Str, count: Int) -> Str {
  var result = ""
  for _ in range(count) { result += value }
  result
}

test captured_health_matches_node { |ctx|
  let root = test.temp_dir(ctx, name: "health")?
  let valid = """{"service":"stats","status":"ok","checks":{}}"""
  let prefix = """{"service":"stats","status":"ok","checks":{"db":{"status":"ok","detail": """ + "\""
  let suffix = "\"}}}"
  let cases: List[Case] = [
    example(valid, true),
    example("""{"service":"stats","status":"degraded","release":"r","checks":{"db":{"status":"down","ms":1.0,"detail":"ok"}}}""", true),
    example("""{"service":"other","status":"ok","checks":{}}""", false),
    example("""{"status":"ok","checks":{}}""", false),
    example("""{"service":"stats","status":"down","checks":{}}""", false),
    example("""{"service":"stats","checks":{}}""", false),
    example("""{"service":"stats","status":"ok","checks":{},"extra":true}""", true),
    # XSH's JSON decoder rejects duplicate names; never turn that into an OK.
    example("""{"service":"other","service":"stats","status":"ok","checks":{}}""", true, supported: false),
    example("""{"service":"stats","status":"ok"}""", false),
    example("""{"service":"stats","status":"ok","checks":null}""", false),
    example("""{"service":"stats","status":"ok","checks":[]}""", false),
    example("""{"service":"stats","status":"ok","checks":{"":{"status":"ok"}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":null}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"bad"}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":null}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":-1}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":1.5}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":true}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":1e2}}}""", true),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":9007199254740991}}}""", true),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","ms":9007199254740992}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{"a":{"status":"ok","detail":null}}}""", false),
    example("""{"service":"stats","status":"ok","checks":{},"release":null}""", false),
    example("null", false), example("[]", false), example("{", false), example("", false),
    example(null, false), example(valid, false, status: 201), example(valid, false, status: 503),
    example(valid, false, content_type: null), example(valid, false, content_type: "text/json"),
    example(valid, true, content_type: " Application/JSON ; charset=utf-8"),
    example(valid, false, content_type: "application/json x"),
    example(valid + repeated(" ", 4096 - valid.byte_len()), true),
    example(valid + repeated(" ", 4097 - valid.byte_len()), false),
    example(prefix + repeated("é", 2030) + suffix, false),
    example(prefix + repeated("x", 256) + suffix, true),
    example(prefix + repeated("x", 257) + suffix, false),
    example(prefix + repeated("é", 256) + suffix, true),
    example(prefix + repeated("😀", 128) + suffix, true),
    example(prefix + repeated("😀", 129) + suffix, false),
    example(prefix + repeated("\\uD83D\\uDE00", 128) + suffix, true),
    example(prefix + repeated("\\uD83D\\uDE00", 129) + suffix, false),
  ]
  let file = root / "cases.json"
  file.write(json.encode(cases)?)
  let node = run.capture --text --timeout=10s node --input-type=module -e $ORACLE $file
  assert node.status.ok, node.stderr
  let expected = json.decode(node.stdout)?.require(List[health.HealthResult])?
  let observed = [health.interpret(case.response) for case in cases]
  assert observed.len() == cases.len() and expected.len() == cases.len()
  for index in range(cases.len()) {
    assert expected[index].ok == cases[index].expected, f"Node case {index}"
    if cases[index].supported {
      assert observed[index].ok == expected[index].ok, f"parity case {index}"
    } else {
      assert !observed[index].ok, f"unsupported case {index}"
    }
  }
}
