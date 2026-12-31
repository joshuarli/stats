# XSH Linux agent

This package is the Stats Linux agent written in XSH: the same samples, wire
format and upload rules as the Rust agent in `agent/`. It is a pilot. The Rust
agent is what runs in production, and no host is registered to this one.

```sh
xsh packages/xsh-wire/agent.xsh -- once
xsh packages/xsh-wire/agent.xsh -- start /etc/stats/agent.json
```

`once` prints one sample as JSON without network access. `start` reads the Rust
agent's configuration file, runs in the foreground and stops on SIGTERM or
SIGINT after it sends what is queued. The configuration and token files must
belong to the caller and exclude group and other access. Never give two agents
the same host registration: their sequence numbers would collide.

| File | Contents |
| --- | --- |
| `agent.xsh` | The loop, the HTTP exchange and the commands |
| `collector.xsh` | Reads one sample |
| `power.xsh` | Processor energy and battery discharge |
| `services.xsh` | CPU, memory and disk use of configured services |
| `files.xsh` | Bounded reads of small kernel files |
| `parse.xsh` | Parsers for procfs, sysfs and cgroup text, without effects |
| `batch.xsh` | STB2 encoder |
| `ack.xsh` | STA2 acknowledgment decoder and encoder |
| `delivery.xsh` | Queue bound, retry delays and the meaning of each failure, without effects |
| `config.xsh` | Configuration and token files |

## Differences from the Rust agent

- **No local awareness service.** `stats status`, `stats ps` and the other local
  commands talk to the Rust agent.
- **No block latency histogram**, which the Rust agent reads through eBPF when it
  is built with that feature. The `block` family is accepted and stays empty.
- **Counters stop at 2^63 - 1.** XSH's Int is signed. A counter above it makes its
  group, or that disk or interface, unavailable.
- **The clock includes suspend.** Sequence numbers and `monoMs` come from the boot
  clock, where Rust uses the monotonic clock.
- **One loop does the work of Rust's two threads**, so a slow upload can delay a
  sample by up to `requestTimeoutMs`.
- **JSON from `once` uses numbers** where Rust prints decimal strings, with load in
  thousandths and pressure in hundredths.

## Checks

`cd packages/xsh-wire && xsht test` covers the parsers, power and service
readings on constructed trees, configuration, upload rules and both codecs. The batch encoder must reproduce the shared golden frames
in `fixtures/v2/frames` byte for byte, in delta and absolute form. Four sources
hold counters above 2^63 - 1, and the test names them.

The integration test starts a temporary installation, runs the agent until it has
sent one batch from its timer and one from its final flush, and reads the history
back. It needs Linux, the Node test dependencies and the built dashboard assets:

```sh
mkdir -p .work/tmp
STATS_XSH="$(command -v xsh)" node --experimental-strip-types --test --test-name-pattern='XSH Linux agent' cloudflare/test/node-e2e/server.test.ts
```
