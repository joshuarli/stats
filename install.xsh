#!/usr/bin/env xsh
##! Install the stats agent binary and service unit on Linux or macOS.

proc exit_code(status: Status) -> Int {
  match status.shell_code() {
    Ok(code) => code
    Err(_) => 127
  }
}

proc env_default(name: Str, fallback: Str) -> Str {
  let value = env.get_or(name, "")?
  return if value == "" { fallback } else { value }
}

proc download(url: Str, dest: Str) {
  if process.which("curl") is Ok(_) {
    let status = run.status curl -fsSL -o $dest $url
    if !status.ok {
      exit exit_code(status)
    }
    return
  }
  if process.which("wget") is Ok(_) {
    let status = run.status wget -qO $dest $url
    if !status.ok {
      exit exit_code(status)
    }
    return
  }
  eprint "curl or wget required"
  exit 1
}

proc sha256_check(file: Str, expected: Str) -> Bool {
  let plan = process.command_argv("sha256sum", ["sha256sum", file])
  let result = match process.capture(plan) {
    Ok(value) => value
    Err(_) => { return false }
  }
  if !result.status.ok {
    return false
  }
  let text = result.stdout.utf8() ?? ""
  let fields = text.fields()
  if fields.is_empty() {
    return false
  }
  return fields[0] == expected
}

proc latest_version(repo: Str, requested: Str) -> Str {
  if requested != "latest" {
    return requested
  }
  var text = ""
  if process.which("curl") is Ok(_) {
    let result = run.capture --text curl -fsSL f"https://api.github.com/repos/{repo}/releases/latest"
    text = result.stdout
  } else if process.which("wget") is Ok(_) {
    let result = run.capture --text wget -qO- f"https://api.github.com/repos/{repo}/releases/latest"
    text = result.stdout
  } else {
    return "0.1.0"
  }
  let tag_pattern = regex.compile("^.*\"tag_name\":.*\"([^\"]+)\".*$")?
  for line in text.lines() {
    if "\"tag_name\":" in line {
      let captures = tag_pattern.captures(line)
      if captures.len() > 1 {
        return captures[1]
      }
    }
  }
  return ""
}

proc systemd_unit() -> Str {
  return """
[Unit]
Description=Stats telemetry agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/stats --config /etc/stats/agent.json
Restart=always
RestartSec=5s
User=stats
Group=stats
# Agents of every local user read resource warnings from this socket.
Environment=STATS_AWARENESS_SOCKET=/run/stats/awareness-v1.sock
RuntimeDirectory=stats
RuntimeDirectoryPreserve=restart
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true

[Install]
WantedBy=multi-user.target
""" + "\n"
}

proc openrc_unit() -> Str {
  return r"""
#!/sbin/openrc-run

name="stats"
description="Static-musl host telemetry agent"
command="/usr/local/bin/stats"
command_args="--config /etc/stats/agent.json"
command_user="stats:stats"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/stats.log"
error_log="/var/log/stats.log"

# Agents of every local user read resource warnings from this socket.
export STATS_AWARENESS_SOCKET="/run/stats/awareness-v1.sock"

start_pre() {
  checkpath -d -m 0755 -o stats:stats "${STATS_AWARENESS_SOCKET%/*}" ||
    ewarn "stats: no socket directory; local resource warnings will be unavailable"
  return 0
}

depend() {
  need net
  after firewall
}
""" + "\n"
}

proc launchd_plist(home: Str) -> Str {
  return f"""
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>xyz.17166969.stats</string>
  <key>ProgramArguments</key>
  <array>
    <string>{home}/.local/bin/stats</string>
    <string>--config</string>
    <string>{home}/.config/stats/agent.json</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>30</integer>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardErrorPath</key>
  <string>{home}/Library/Logs/stats.log</string>
</dict>
</plist>
""" + "\n"
}

let repo = env_default("STATS_REPO", "joshuarli/stats")
let version_setting = env_default("STATS_VERSION", "latest")
let install_dir = env_default("STATS_INSTALL_DIR", "/usr/local/bin")
let config_dir = env_default("STATS_CONFIG_DIR", "/etc/stats")
let user = env_default("STATS_USER", "stats")

let os_output = run.capture --text uname -s
if !os_output.status.ok {
  exit exit_code(os_output.status)
}
let os_name = os_output.stdout.trim()
let arch_output = run.capture --text uname -m
if !arch_output.status.ok {
  exit exit_code(arch_output.status)
}
let arch = arch_output.stdout.trim()

let id_output = run.capture --text id -u
let is_root = id_output.status.ok and id_output.stdout.trim() == "0"
if !is_root and os_name != "Darwin" {
  eprint "This installer must run as root on Linux"
  exit 1
}

let version = latest_version(repo, version_setting)
let version_num = if version.starts_with("v") { version[1..] } else { version }

print f"Installing stats {version}"

let tmp_raw = env.get_or("TMPDIR", "")?
let tmp_base = if tmp_raw == "" { "/tmp" } else { tmp_raw }

if os_name == "Linux" {
  var binary = ""
  if arch == "x86_64" {
    binary = f"stats-{version_num}-x86_64-unknown-linux-musl"
  } else if arch == "aarch64" or arch == "arm64" {
    binary = f"stats-{version_num}-aarch64-unknown-linux-musl"
  } else {
    eprint f"Unsupported architecture {arch}"
    exit 1
  }
  let base_url = f"https://github.com/{repo}/releases/download/{version}"
  let tmp_root = fs.open_root(Path(tmp_base))?
  with work_root = tmp_root.tempdir(prefix: "stats-install.")? {
    let work = work_root.host_path()?
    cd (work) {
      download(f"{base_url}/{binary}", "stats")
      download(f"{base_url}/SHA256SUMS", "SHA256SUMS")
      let manifest = match p"SHA256SUMS".read_text() {
        Ok(text) => text
        Err(_) => ""
      }
      var count = 0
      var digest = ""
      for line in manifest.lines() {
        let fields = line.fields()
        if fields.len() >= 2 and fields[1] == binary {
          count += 1
          digest = fields[0]
        }
      }
      if count != 1 or digest.count_chars() != 64 or !rx"^[0-9a-fA-F]{64}$".matches(digest) {
        eprint "SHA256 manifest must contain exactly one valid asset digest"
        exit 1
      }
      let expected = digest.lower()
      if !sha256_check("stats", expected) {
        eprint "SHA256 verification failed"
        exit 1
      }
      print "SHA256 verified"

      p"stats".chmod(0o755)?
      Path(install_dir).mkdir()?
      Path(config_dir).mkdir()?

      let user_check = run.capture --text id $user
      if !user_check.status.ok {
        if process.which("useradd") is Ok(_) {
          let _ = run.status useradd --system --no-create-home --shell /usr/sbin/nologin $user
        } else if process.which("adduser") is Ok(_) {
          let _ = run.status adduser -S -D -H -s /sbin/nologin $user
        }
      }

      let installed_path = Path(install_dir) / "stats"
      let installed_text = installed_path.display()
      let install_status = run.status install -m 0755 stats $installed_text
      if !install_status.ok {
        exit exit_code(install_status)
      }
      let _ = run.status chown root:root $installed_text

      let systemd_dir = Path("/run/systemd/system")
      let systemd_kind = match systemd_dir.kind() {
        Ok(kind) => kind ?? ""
        Err(_) => ""
      }
      var init_name = "unknown"
      if process.which("systemctl") is Ok(_) and systemd_kind == "dir" {
        init_name = "systemd"
      } else if process.which("rc-service") is Ok(_) or Path("/etc/init.d").is_dir()? {
        init_name = "openrc"
      }
      print f"Detected init system: {init_name}"
      if init_name == "systemd" {
        p"/etc/systemd/system/stats.service".write(systemd_unit())?
        let reload = run.status systemctl daemon-reload
        if !reload.ok {
          exit exit_code(reload)
        }
        print "Installed systemd service to /etc/systemd/system/stats.service"
        print "Edit /etc/stats/agent.json and /etc/stats/token, then run: systemctl enable --now stats"
      } else if init_name == "openrc" {
        p"/etc/init.d/stats".write(openrc_unit())?
        p"/etc/init.d/stats".chmod(0o755)?
        print "Installed OpenRC service to /etc/init.d/stats"
        print "Edit /etc/stats/agent.json and /etc/stats/token, then run: rc-update add stats default && rc-service stats start"
      } else {
        print "Unknown init system. Install supervisord or run manually:"
        print f"  stats --config {config_dir}/agent.json"
      }
    }?
  }?
} else if os_name == "Darwin" {
  var binary = ""
  if arch == "arm64" {
    binary = f"stats-{version_num}-aarch64-apple-darwin"
  } else {
    eprint f"Unsupported architecture {arch}"
    exit 1
  }
  let base_url = f"https://github.com/{repo}/releases/download/{version}"
  let home = env.get_or("HOME", "")?
  let tmp_root = fs.open_root(Path(tmp_base))?
  with work_root = tmp_root.tempdir(prefix: "stats-install.")? {
    let work = work_root.host_path()?
    cd (work) {
      download(f"{base_url}/{binary}", "stats")
      download(f"{base_url}/SHA256SUMS", "SHA256SUMS")
      let manifest = match p"SHA256SUMS".read_text() {
        Ok(text) => text
        Err(_) => ""
      }
      var count = 0
      var digest = ""
      for line in manifest.lines() {
        let fields = line.fields()
        if fields.len() >= 2 and fields[1] == binary {
          count += 1
          digest = fields[0]
        }
      }
      if count != 1 or digest.count_chars() != 64 or !rx"^[0-9a-fA-F]{64}$".matches(digest) {
        eprint "SHA256 manifest must contain exactly one valid asset digest"
        exit 1
      }
      let expected = digest.lower()
      if !sha256_check("stats", expected) {
        eprint "SHA256 verification failed"
        exit 1
      }
      print "SHA256 verified"

      p"stats".chmod(0o755)?
      let local_bin = Path(home) / ".local/bin"
      let local_config = Path(home) / ".config/stats"
      local_bin.mkdir()?
      local_config.mkdir()?
      let installed_text = (local_bin / "stats").display()
      let install_status = run.status install -m 0755 stats $installed_text
      if !install_status.ok {
        exit exit_code(install_status)
      }

      (Path(home) / "Library/LaunchAgents").mkdir()?
      (Path(home) / "Library/Logs").mkdir()?
      (Path(home) / "Library/LaunchAgents/xyz.17166969.stats.plist").write(launchd_plist(home))?
      print f"Installed binary to {home}/.local/bin/stats"
      print f"Installed launchd agent to {home}/Library/LaunchAgents/xyz.17166969.stats.plist"
      print f"Edit {home}/.config/stats/agent.json and token, then run:"
      let uid_check = run.capture --text id -u
      let uid = if uid_check.status.ok { uid_check.stdout.trim() } else { "" }
      print f"  launchctl bootstrap gui/{uid} {home}/Library/LaunchAgents/xyz.17166969.stats.plist"
    }?
  }?
} else {
  eprint f"Unsupported OS: {os_name}"
  exit 1
}

print "Installation complete"
