use projects

proc run_project_pair(body: Str, machine: Bool) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = if machine { ["projects", "--origin", origin, "--json"] } else { ["projects", "--origin", origin] }
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]),
    process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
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

      assert head != null and head.target == "/api/v1/projects"
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let text = output as Str
      if machine {
        let envelope = json.decode(text)?.require(Map[Any])?
        yield json.encode(envelope.set("generatedAtMs", 0))?
      } else {
        yield text
      }

      var errors = b""
      while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
      let status = wait child?
      fail f"command failed: {text} {errors as Str}" when ! status.ok
    }
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0]}\nnode: {outputs[1]}" }
  assert outputs[0] == outputs[1]
}

test project_command_matches_node_text_and_json {
  let body = """[
    {"id":"zeta","name":"Unicode 😀","worker":"z-worker","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[],"collector":{"lastRunAtMs":0,"lastSuccessAtMs":null,"lastError":"failure","stale":true},"ignored":"extra"},
    {"id":"alpha","name":"Alpha","worker":"a","workerBilling":"requests-and-cpu","buckets":["bucket"],"durableObjectNamespaces":[],"d1Databases":[],"probes":[{"name":"ready","url":"https://example.test/","ignored":true}],"collector":{"lastRunAtMs":42e0,"lastSuccessAtMs":0.0,"lastError":null,"stale":false,"ignored":true}},
    {"id":"m-2","name":"M","worker":"middle","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[],"collector":{"lastRunAtMs":null,"lastSuccessAtMs":253402300800000,"lastError":null,"stale":false}},
    {"id":"m-3","name":"M","worker":"middle","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[],"collector":{"lastRunAtMs":9007199254740991,"lastSuccessAtMs":8640000000000000,"lastError":null,"stale":false}}
  ]"""
  let _ = projects.render(json.decode(body)?, true)?
  for machine in [false, true] {
    run_project_pair(body, machine)
    run_project_pair("[]", machine)
  }
}

test project_contract_rejects_missing_and_invalid_collectors {
  let base = """{"id":"a","name":"A","worker":"a","workerBilling":"cpu-only","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[],"collector":COLLECTOR}"""
  for collector in ["{}", "{\"lastRunAtMs\":null,\"lastSuccessAtMs\":null,\"stale\":false}", "{\"lastRunAtMs\":-1,\"lastSuccessAtMs\":null,\"lastError\":null,\"stale\":false}", "{\"lastRunAtMs\":0.5,\"lastSuccessAtMs\":null,\"lastError\":null,\"stale\":false}", "{\"lastRunAtMs\":null,\"lastSuccessAtMs\":9007199254740992,\"lastError\":null,\"stale\":true}"] {
    let data = json.decode("[" + base.replace("COLLECTOR", with: collector) + "]")?
    assert projects.render(data, true) is Err(_)
  }
}
