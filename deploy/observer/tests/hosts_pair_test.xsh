use hosts-check as hosts_check

const OBSERVER = r"""
use deploy.observer.hosts-check as hosts_check
cli main(origin: Str, names: Str) {
  let runtime = process.which("xsh")?
  let observed = hosts_check.check_xsh(runtime, p"packages/xsh-statsctl/statsctl.xsh", origin, names, 5s)?
  print (json.encode(observed.wire)?)
}
"""

const NODE = r"""
import {writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
const dir = process.argv[1];
const real = pathToFileURL(resolve('cloudflare/src/cli/statsctl.ts')).href;
writeFileSync(resolve(dir, 'statsctl.mjs'), `import {main as real} from ${JSON.stringify(real)}; export function main(args, options) { return real([...args, '--origin', process.env.TEST_ORIGIN], options); }`);
process.argv[1] = './deploy/observer/runner-health.xsh';
const {hostsCheck} = await import('./deploy/observer/observer.mjs');
process.stdout.write(JSON.stringify(await hostsCheck(resolve(dir, 'statsctl'), process.argv[2], 5000)));
"""

test rejects_non_loopback_origins_before_launch [process, error] {
  for origin in ["https://example.com:443", "http://127.0.0.2:80", "http://localhost:65536", "http://localhost:80\n", "http://localhost:80/path"] {
    assert hosts_check.check_xsh(p"missing-runtime", p"missing-script", origin, "alpha", 1s) is Err(_)
  }
}

proc pair(body: Str, status: Int, names: Str, expected_ok: Bool) {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"observer.xsh", OBSERVER)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let commands = [
    process.command_argv("xsh", ["xsh", dir / "observer.xsh", "--", origin, names], env: {XSH_MODULE_PATH: "."}),
    process.command_argv("node", ["node", "--experimental-strip-types", "--input-type=module", "-e", NODE, dir, names], env: {TEST_ORIGIN: origin}),
  ]
  let outputs: List[Str] = collect {
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null {
        request = bytes.concat([request, connection.recv(4096, timeout: 5s)?])
        head = net.parse_request_head(request)?
      }

      assert head != null and head.target == "/api/v1/hosts"
      connection.send(
        bytes.from_text(
          f"HTTP/1.1 {status} Synthetic\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}",
        ),
        timeout: 5s,
      )
      connection.close()
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      var errors = b""
      while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
      let finished = wait child?
      assert finished.ok, errors as Str
      let observation = json.decode(output as Str)?.require(Map[Any])?
      assert observation.get("ok")?.require(Bool)? == expected_ok
      let result = observation.get("result")?.require(Map[Any])?
      yield json.encode(observation.set("result", result.set("generatedAtMs", 0)))?
    }
  }
  assert outputs[0] == outputs[1]
}

test observer_and_real_statsctl_match_node [fs, net, process, error] {
  let healthy = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"reporting","staleAfterMs":120000},"collection":{"sampleIntervalMs":10000}}],"retiredHosts":0}"""
  let stale = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"stale","staleAfterMs":120000},"collection":{"sampleIntervalMs":10000}}],"retiredHosts":0}"""
  pair(healthy, 200, "alpha", true)
  pair(stale, 200, "alpha", false)
  pair(healthy, 200, "missing", false)
  pair(healthy, 200, "alpha,missing", false)
  pair("{}", 200, "alpha", false)
  pair("{}", 500, "alpha", false)
}

test real_statsctl_timeout_is_bounded [fs, net, process, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"observer.xsh", OBSERVER.replace("5s", with: "200ms"))
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "observer.xsh", "--", origin, "alpha"], env: {XSH_MODULE_PATH: "."})
  let child = process.spawn_duplex(command, lifetime: 5s)?
  let connection = listener.accept(timeout: 3s)?
  var output = b""
  while let part = child.read_stdout(65536, timeout: 3s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  connection.close()
  assert status.ok
  let observation = json.decode(output as Str)?.require(Map[Any])?
  assert observation.get("ok")?.require(Bool)? == false
  assert "result" not in observation
}
