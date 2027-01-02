use config
use services

const HOST = "h_0123456789abcdef0123456789abcdef"

pure text(rest: Str = "", endpoint: Str = "https://stats.example/", host: Str = HOST) -> Str {
  f"""{{"endpoint": "{endpoint}", "hostId": "{host}", "tokenFile": "token"{rest}}}"""
}

test defaults_match_the_rust_agent {
  let settings = config.decode(text(), p"/etc/stats")?
  assert settings.endpoint == "https://stats.example" and settings.token_file == p"/etc/stats/token"
  assert settings.sample_ms == 15000 and settings.upload_ms == 30000 and settings.queue == 16 and settings.timeout_ms == 10000
  assert settings.scope.families == config.FAMILIES and settings.scope.services.is_empty()
}

test a_token_file_is_relative_to_the_configuration_or_absolute {
  let absolute = text().replace("\"tokenFile\": \"token\"", with: "\"tokenFile\": \"/run/secrets/stats\"")
  assert config.decode(text(), p"/etc/stats")?.token_file == p"/etc/stats/token"
  assert config.decode(absolute, p"/etc/stats")?.token_file == p"/run/secrets/stats"
}

test choices_are_read {
  let settings = config.decode(text(rest: """, "sampleIntervalMs": 20000, "maxQueueSamples": 4, "includeVirtualFilesystems": true,
    "families": ["cpu", "services"], "services": [{"name": "web", "unit": "nginx.service"}]"""), p"/")?
  assert settings.sample_ms == 20000 and settings.queue == 4 and settings.scope.virtual_filesystems and !settings.scope.virtual_interfaces
  assert settings.scope.services == [services.ServiceCgroup(name: "web", cgroup: "system.slice/nginx.service")]
}

test refuses_what_the_rust_agent_refuses {
  let web = "{\"name\": \"web\", \"unit\": \"a.service\"}"
  for rest in [
    ", \"extra\": 1", ", \"sampleIntervalMs\": 14999", ", \"uploadIntervalMs\": 9999", ", \"maxQueueSamples\": 0", ", \"requestTimeoutMs\": 30001",
    ", \"families\": [\"disks\"]", ", \"families\": [\"cpu\", \"cpu\"]", ", \"families\": [\"cpu\", \"disk\"]",
    f", \"services\": [{web}, {web}]", ", \"services\": [{\"name\": \"Web\", \"unit\": \"a.service\"}]", ", \"services\": [{\"name\": \"web\", \"unit\": \"a\"}]",
  ] { assert config.decode(text(rest:), p"/") is Err(_), rest }
  for endpoint in ["http://stats.example", "https://", "https://a@b", "https://a/?q", "https://a b", "ftp://a", "http://127.0.0.1", ""] {
    assert config.decode(text(endpoint:), p"/") is Err(_), endpoint
  }
  assert config.decode(text(endpoint: "http://127.0.0.1:8080"), p"/") is Ok(_)
  assert config.decode(text(host: "h_123"), p"/") is Err(_)
}

test a_token_file_must_be_private_and_well_formed { |ctx|
  let path = fp"{test.temp_dir(ctx, name: "token")?}/token"
  let good = "nft_0123456789012345678901234567890123456789-_x"
  path.write(good + "\n")?
  path.chmod(0o600)?
  assert config.token(path)? == good
  path.chmod(0o640)?
  assert config.token(path) is Err(_)
  path.chmod(0o600)?
  path.write("nft_short")?
  assert config.token(path) is Err(_)
}
