use config

proc base(directory: Path) -> Map[Str] {
  var env_map: Map[Str] = {}
  env_map["STATS_DATA_DIR"] = directory.display()
  env_map["STATS_AUTH"] = "tailscale"
  env_map
}

proc with_value(env_map: Map[Str], key: Str, value: Str) -> Map[Str] {
  var copy = env_map
  copy[key] = value
  copy
}

proc without(env_map: Map[Str], key: Str) -> Map[Str] {
  var copy = env_map
  copy = copy.remove(key)
  copy
}

proc rejects(env_map: Map[Str], fragment: Str) {
  match config.parse(env_map) {
    Ok(_) => test.fail(f"accepted configuration for {fragment}")
    Err(problem) => assert fragment in problem.message, f"expected {fragment} in {problem.message}"
  }
}

test defaults_and_parses_supported_listeners {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let env_map = base(directory)
    let parsed = config.parse(env_map)?
    assert parsed.database_path == directory / "stats.sqlite"
    assert parsed.auth.kind == .Tailscale
    assert parsed.listen.kind == .Tcp and parsed.listen.host == "127.0.0.1" and parsed.listen.port == 18791
    let v6 = config.parse(with_value(env_map, "STATS_LISTEN", "[::1]:0"))?
    assert v6.listen.kind == .Tcp and v6.listen.host == "::1" and v6.listen.port == 0
    let socket = directory / "s.sock"
    let unix = config.parse(with_value(env_map, "STATS_LISTEN", f"unix:{socket.display()}"))?
    assert unix.listen.kind == .Unix and unix.listen.path == socket
    let secret = directory / "secret"
    secret.write("shared-secret\n", mode: 0o600)
    let gateway_env = with_value(with_value(env_map, "STATS_AUTH", "gateway"), "STATS_GATEWAY_SECRET_FILE", secret.display())
    let gateway = config.parse(gateway_env)?
    assert gateway.auth.kind == .Gateway and gateway.auth.secret == "shared-secret"
    let commit_env = with_value(with_value(env_map, "STATS_SOURCE_COMMIT", "abcdef0"), "APPLICATION_EVENTS_RELEASE", "release-123")
    let commit = config.parse(commit_env)?
    assert commit.source_commit == "abcdef0" and commit.release == "release-123"
  }
}

test rejects_invalid_configuration {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let env_map = base(directory)
    rejects(with_value(env_map, "STATS_SOURCE_COMMIT", "invalid secret"), "STATS_SOURCE_COMMIT")
    rejects(with_value(env_map, "STATS_AUTH", "invalid"), "STATS_AUTH")
    rejects(with_value(env_map, "STATS_AUTH", "gateway"), "STATS_GATEWAY_SECRET_FILE")
    let absent = directory / "absent"
    rejects(with_value(with_value(env_map, "STATS_AUTH", "gateway"), "STATS_GATEWAY_SECRET_FILE", absent.display()), "STATS_GATEWAY_SECRET_FILE cannot be read")
    let multiline = directory / "multiline"
    multiline.write("two\nlines")
    rejects(with_value(with_value(env_map, "STATS_AUTH", "gateway"), "STATS_GATEWAY_SECRET_FILE", multiline.display()), "single-line secret")
    rejects(with_value(env_map, "STATS_DATA_DIR", absent.display()), "does not exist")
    let file = directory / "not-a-dir"
    file.write("x")
    rejects(with_value(env_map, "STATS_DATA_DIR", file.display()), "not a directory")
    rejects(without(env_map, "STATS_AUTH"), "STATS_AUTH is required")
    rejects(without(env_map, "STATS_DATA_DIR"), "STATS_DATA_DIR is required")
    rejects(with_value(env_map, "STATS_LISTEN", "localhost:18791"), "STATS_LISTEN")
    rejects(with_value(env_map, "STATS_LISTEN", "127.0.0.1:70000"), "STATS_LISTEN")
    rejects(with_value(env_map, "STATS_LISTEN", "127.0.0.1"), "STATS_LISTEN")
    rejects(with_value(env_map, "STATS_LISTEN", "999.1.1.1:80"), "STATS_LISTEN")
    rejects(with_value(env_map, "STATS_LISTEN", "[gg::1]:80"), "STATS_LISTEN")
    rejects(with_value(env_map, "STATS_LISTEN", "unix:relative.sock"), "absolute")
    let missing_dir_socket = directory / "absent" / "s.sock"
    rejects(with_value(env_map, "STATS_LISTEN", f"unix:{missing_dir_socket.display()}"), "directory")
  }
}
