"""Guest half of the resource-awareness contention check; bench/awareness-contention.sh boots it.

Runs only inside the disposable VM. It drives the shipped agent with production settings while the
guest is short of CPU, memory or both, and prints one JSON line per event on stdout. A separate
locked, high-priority process reads the kernel's pressure figures every 100 ms, so the reference
time of an episode does not come from the agent.
"""
import ctypes
import json
import mmap
import multiprocessing as mp
import os
import random
import resource
import select
import signal
import socket
import subprocess
import sys
import threading
import time

STATS = "/usr/local/bin/stats"
STATE = "/run/awareness/stats"
SOCKET = STATE + "/awareness-v1.sock"
CRITICAL_FULL = 10.0
CRITICAL_SOME = 20.0
RECEIPT_TIMEOUT = 90.0
RECOVERY_TIMEOUT = 150.0
FREE_MIB = 140
THRASH_MIB = 260
THRASHERS = 24
# The reference and the agent read a figure that moves every 2 s at different moments.
REFERENCE_SKEW = 0.5
# Three one-minute windows of growth, plus the scans at either end.
GROWTH_RECEIPT_TIMEOUT = 200


def now():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


failures = []


def expect(held, what):
    if not held:
        failures.append(what)


def emit(kind, **fields):
    print("@@" + json.dumps({"kind": kind, "at": round(now(), 3), **fields}), flush=True)


def expendable():
    with open("/proc/self/oom_score_adj", "w") as f:
        f.write("1000")


def psi():
    out = {}
    for line in open("/proc/pressure/memory"):
        kind, *fields = line.split()
        out[kind] = float(fields[0].split("=")[1])
    return out["some"], out["full"]


def available_mib():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) // 1024


def reference(some, full, low, crossed, reset):
    """Publishes the peak figures and the first time they met the documented critical rule."""
    ctypes.CDLL(None).mlockall(3)
    os.nice(-15)
    scarce = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") / (1 << 20) / 10
    while True:
        if reset.value:
            some.value = full.value = crossed.value = 0.0
            low.value = 1e9
            reset.value = 0
        s, f = psi()
        some.value, full.value = max(some.value, s), max(full.value, f)
        available = available_mib()
        low.value = min(low.value, available)
        if (f >= CRITICAL_FULL or s >= CRITICAL_SOME and available < scarce) and not crossed.value:
            crossed.value = now()
        time.sleep(0.1)


def spin():
    expendable()
    while True:
        pass


def thrash(seed):
    """Reuses slightly more file pages than fit in memory, so the kernel keeps evicting pages it needs again."""
    expendable()
    size = THRASH_MIB << 20
    with open("/dev/vda", "rb") as disk:
        area = mmap.mmap(disk.fileno(), size, prot=mmap.PROT_READ)
        rng = random.Random(seed)
        while True:
            area[rng.randrange(size)]


def hold(mib):
    """Keeps anonymous memory, which cannot be reclaimed without swap."""
    expendable()
    block = bytearray(mib << 20)
    for i in range(0, len(block), 4096):
        block[i] = 1
    signal.pause()


def churn():
    expendable()
    while True:
        subprocess.run(["/bin/true"])


def grow(mib_per_minute, minutes):
    expendable()
    blocks, step = [], 8
    for _ in range(int(mib_per_minute * minutes / step)):
        block = bytearray(step << 20)
        for i in range(0, len(block), 4096):
            block[i] = 1
        blocks.append(block)
        time.sleep(60.0 * step / mib_per_minute)
    signal.pause()


class Pool:
    def __init__(self):
        self.children = []

    def add(self, count, target, *args):
        for i in range(count):
            child = mp.Process(target=target, args=args if args else ((i,) if target is thrash else ()), daemon=True)
            child.start()
            self.children.append(child)

    def stop(self):
        for child in self.children:
            child.kill()
        for child in self.children:
            child.join()
        self.children = []


def call(op, timeout=5.0, **fields):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(SOCKET)
        s.sendall(json.dumps({"version": 1, "op": op, **fields}).encode() + b"\n")
        return json.loads(s.makefile().readline())


class Supervisor(threading.Thread):
    """An ordinary-priority follower, the way a waiting launcher receives warnings."""

    def __init__(self):
        super().__init__(daemon=True)
        self.events, self.frames, self.stale, self.silences = [], [], [], []
        self.changed = threading.Condition()

    def run(self):
        after = None
        while True:
            try:
                with socket.socket(socket.AF_UNIX) as s:
                    s.connect(SOCKET)
                    request = {"version": 1, "op": "follow"}
                    if after is not None:
                        request["after"] = after
                    s.sendall(json.dumps(request).encode() + b"\n")
                    for line in s.makefile():
                        frame, at = json.loads(line), now()
                        with self.changed:
                            self.frames.append(at)
                            if frame.get("stale"):
                                self.stale.append(at)
                            if frame.get("cursor") is not None:
                                after = frame["cursor"]
                            found = [frame["event"]] if frame.get("event") else frame.get("events") or []
                            for event in found:
                                after = max(after or 0, event["sequence"])
                                self.events.append((at, event))
                            self.changed.notify_all()
            except OSError:
                pass
            with self.changed:
                self.silences.append(now())
            time.sleep(0.25)

    def wait(self, start, rule, transitions, timeout):
        deadline = now() + timeout
        with self.changed:
            while True:
                for at, event in self.events[start:]:
                    if event["rule"] == rule and event["transition"] in transitions:
                        return at, event
                if now() >= deadline:
                    return None, None
                self.changed.wait(min(1.0, max(0.01, deadline - now())))


def agent_usage(pid):
    out = {}
    for line in open(f"/proc/{pid}/status"):
        key, _, value = line.partition(":")
        if key in ("VmRSS", "VmHWM", "Threads"):
            out[key] = int(value.split()[0])
    fields = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    out["cpu_s"] = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
    return out


def oom_kills():
    for line in open("/proc/vmstat"):
        if line.startswith("oom_kill "):
            return int(line.split()[1])


class StalledUpload(threading.Thread):
    """Accepts uploads and never answers."""

    def __init__(self):
        super().__init__(daemon=True)
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.held = []

    def run(self):
        while True:
            self.held.append(self.listener.accept()[0])


def start_agent(port):
    os.makedirs("/etc/stats", exist_ok=True)
    with open("/etc/stats/token", "w") as f:
        f.write("nft_" + "0" * 43)
    os.chmod("/etc/stats/token", 0o600)
    config = {"endpoint": f"http://127.0.0.1:{port}", "hostId": "h_" + "0" * 32, "tokenFile": "/etc/stats/token"}
    with open("/etc/stats/agent.json", "w") as f:
        json.dump(config, f)
    os.chmod("/etc/stats/agent.json", 0o600)
    agent = subprocess.Popen([STATS, "--config", "/etc/stats/agent.json"], env={"XDG_RUNTIME_DIR": "/run/awareness", "HOME": "/root", "PATH": "/usr/bin:/bin"})
    deadline = now() + 60
    while now() < deadline:
        try:
            if call("status").get("ok"):
                return agent
        except (OSError, ValueError):
            time.sleep(0.2)
    raise SystemExit("the agent did not start")


def block_journal(blocked):
    path = STATE + "/filler"
    if blocked:
        with open(path, "wb", buffering=0) as f:
            try:
                while True:
                    f.write(b"x" * 4096)
            except OSError:
                pass
    elif os.path.exists(path):
        os.remove(path)


class Ages(threading.Thread):
    """Polls status the way a hook does, and keeps latency and sample ages."""

    def __init__(self):
        super().__init__(daemon=True)
        self.rows, self.failures, self.running = [], 0, True

    def run(self):
        while self.running:
            begin = now()
            try:
                coverage = call("status")["status"]["coverage"]
                self.rows.append((now() - begin, coverage.get("pressure_age_ms"), coverage.get("process_age_ms")))
            except (OSError, ValueError, KeyError, TypeError):
                self.failures += 1
            time.sleep(1.0)

    def report(self):
        self.running = False
        self.join()

        def worst(index):
            values = sorted(row[index] for row in self.rows if row[index] is not None)
            return {"p50": values[len(values) // 2], "p95": values[int(len(values) * 0.95)], "max": values[-1]} if values else None

        return {"polls": len(self.rows), "failures": self.failures, "latency_s": worst(0), "pressure_age_ms": worst(1), "process_age_ms": worst(2)}


def pressure_episodes(name, supervisor, shared, cycles, cpu, everything):
    some, full, low, crossed, reset = shared
    background = Pool()
    if cpu:
        background.add(16, spin)
    slow = None
    if everything:
        background.add(2, churn)
        block_journal(True)
        slow = socket.socket(socket.AF_UNIX)
        slow.connect(SOCKET)
        slow.sendall(b'{"version":1,"op":"follow"}\n')
    ages = Ages()
    ages.start()
    for cycle in range(cycles):
        start = len(supervisor.events)
        reset.value = 1
        load = Pool()
        begin = now()
        load.add(1, hold, max(16, available_mib() - FREE_MIB))
        load.add(THRASHERS, thrash)
        at, event = supervisor.wait(start, "host_pressure_critical", ("opening", "escalation"), RECEIPT_TIMEOUT)
        # The stall figures keep rising after the first receipt; a short hold records how far.
        time.sleep(5)
        load.stop()
        reference_at = crossed.value or None
        recovered, _ = supervisor.wait(start, "host_pressure_critical", ("recovery",), RECOVERY_TIMEOUT) if at else (None, None)
        emit("episode", profile=name, cycle=cycle, eligible_after_s=reference_at and round(reference_at - begin, 2), received_after_s=at and round(at - begin, 2),
             latency_s=round(at - reference_at, 2) if at and reference_at else None, missed=not at, recovery_s=recovered and round(recovered - begin, 2),
             peak_some=some.value, peak_full=full.value, low_available_mib=low.value, transitions=[e["transition"] for _, e in supervisor.events[start:]])
        expect(at and reference_at and -REFERENCE_SKEW <= at - reference_at < 5, f"{name} {cycle}: no warning within 5 s of critical pressure")
        expect(recovered, f"{name} {cycle}: no recovery")
        time.sleep(2)
    emit("ages", profile=name, **ages.report())
    background.stop()
    block_journal(False)
    if slow:
        slow.close()


def stream():
    """Reads the disk through the page cache, which stays reclaimable."""
    expendable()
    with open("/dev/vda", "rb", buffering=0) as disk:
        while True:
            if not disk.read(1 << 20):
                disk.seek(0)


def healthy_load(supervisor, shared):
    """A busy host with memory to spare must not warn."""
    some, full, low, crossed, reset = shared
    start = len(supervisor.events)
    reset.value = 1
    load = Pool()
    load.add(16, spin)
    load.add(2, stream)
    load.add(2, churn)
    time.sleep(90)
    load.stop()
    expect(len(supervisor.events) == start, "a busy host with free memory warned")
    emit("healthy_load", warned=[e["rule"] for _, e in supervisor.events[start:]], peak_some=some.value, peak_full=full.value, low_available_mib=low.value)


def suspension(agent, supervisor):
    load = Pool()
    start = len(supervisor.events)
    load.add(1, hold, max(16, available_mib() - FREE_MIB))
    load.add(THRASHERS, thrash)
    at, _ = supervisor.wait(start, "host_pressure_critical", ("opening", "escalation"), RECEIPT_TIMEOUT)
    agent.send_signal(signal.SIGSTOP)
    stopped = now()
    try:
        answered = bool(call("status", timeout=3.0))
    except OSError:
        answered = False
    time.sleep(20)
    agent.send_signal(signal.SIGCONT)
    resumed = now()
    first = None
    while first is None and now() < resumed + 30:
        try:
            status = call("status")["status"]
            first = {"after_s": round(now() - resumed, 2), "stale": status.get("stale"), "coverage": status.get("coverage")}
        except (OSError, ValueError):
            pass
    time.sleep(6)
    expect(at, "suspension: no warning of critical pressure")
    expect(first and first["stale"], "a resumed agent presented old samples as fresh")
    emit("suspension", opened=bool(at), answered_while_stopped=answered, frames_while_stopped=sum(stopped + 1 < t < resumed for t in supervisor.frames),
         first_status=first, transitions=[(round(t - stopped, 2), e["transition"], e["id"]) for t, e in supervisor.events[start:]])
    load.stop()


def restart(agent, supervisor, port):
    load = Pool()
    start = len(supervisor.events)
    load.add(1, hold, max(16, available_mib() - FREE_MIB))
    load.add(THRASHERS, thrash)
    at, opened = supervisor.wait(start, "host_pressure_critical", ("opening", "escalation"), RECEIPT_TIMEOUT)
    time.sleep(3)
    agent.kill()
    agent.wait()
    killed = now()
    time.sleep(5)
    replacement = start_agent(port)
    ready = now()
    time.sleep(10)
    active = call("warnings", active=True).get("warnings") or []
    expect(opened and [w["id"] for w in active] == [opened["id"]], "a restarted agent lost or duplicated the active warning")
    emit("restart", opened=opened and opened["id"], blind_s=round(ready - killed, 2), active=[(w["id"], w.get("status")) for w in active],
         transitions=[(round(t - killed, 2), e["transition"], e["id"]) for t, e in supervisor.events[start:]])
    load.stop()
    return replacement


def growth(supervisor, cpu):
    background = Pool()
    if cpu:
        background.add(16, spin)
    registered = call("register", registration={"pid": os.getpid(), "owner": {"agent": "contention", "run_id": "guest"}})
    start = len(supervisor.events)
    begin = now()
    load = Pool()
    load.add(1, grow, 700, 4.2)
    pid = load.children[0].pid
    at, event = supervisor.wait(start, "process_memory_growth", ("opening",), GROWTH_RECEIPT_TIMEOUT)
    alive = load.children[0].is_alive()
    owned = [w["subject"]["key"]["pid"] for w in call("warnings", pid=os.getpid()).get("warnings") or [] if w.get("subject")]
    owner = event and event.get("owner") or {}
    emit("growth", cpu=cpu, registered=registered, received_after_s=at and round(at - begin, 2), child_alive=alive,
         names_child=bool(event and event["subject"]["key"]["pid"] == pid), owner=owner, owner_query=pid in owned)
    expect(at and alive and pid in owned and event["subject"]["key"]["pid"] == pid, "no growth warning for the child while it ran")
    expect(owner.get("run_id") == "guest", "the growth warning does not name the registered owner")
    load.stop()
    background.stop()
    ended, _ = supervisor.wait(start, "process_memory_growth", ("ended", "recovery"), 180)
    expect(ended, "no end of the growth warning after the child exited")


def main():
    profile, cycles = sys.argv[1], int(sys.argv[2])
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    subprocess.run(["mount", "-t", "tmpfs", "-o", "size=1m,mode=0700", "tmpfs", STATE], check=True)
    shared = tuple(mp.Value("d", v, lock=False) for v in (0.0, 0.0, 1e9, 0.0)) + (mp.Value("i", 0, lock=False),)
    mp.Process(target=reference, args=shared, daemon=True).start()
    upload = StalledUpload()
    upload.start()
    agent = start_agent(upload.port)
    supervisor = Supervisor()
    supervisor.start()
    time.sleep(5)
    emit("start", profile=profile, version=subprocess.run([STATS, "--version"], capture_output=True, text=True).stdout.strip(), cpus=os.cpu_count(), available_mib=available_mib(), agent=agent_usage(agent.pid))
    if profile == "pressure":
        healthy_load(supervisor, shared)
        pressure_episodes("memory", supervisor, shared, cycles, cpu=False, everything=False)
        emit("agent", after="memory", oom_kills=oom_kills(), **agent_usage(agent.pid))
        pressure_episodes("cpu-memory", supervisor, shared, cycles, cpu=True, everything=False)
        emit("agent", after="cpu-memory", oom_kills=oom_kills(), **agent_usage(agent.pid))
        pressure_episodes("combined", supervisor, shared, cycles, cpu=True, everything=True)
        emit("agent", after="combined", oom_kills=oom_kills(), **agent_usage(agent.pid))
        suspension(agent, supervisor)
        time.sleep(60)
        agent = restart(agent, supervisor, upload.port)
        induced = 3 * cycles + 2
    else:
        growth(supervisor, cpu=False)
        growth(supervisor, cpu=True)
        induced = 2
    opened = sorted({event["id"] for _, event in supervisor.events})
    expect(len(opened) == induced, f"{induced} episodes were induced but {len(opened)} were reported")
    expect(agent.poll() is None, "the agent died")
    emit("end", failures=failures, uploads_held=len(upload.held), oom_kills=oom_kills(), agent=agent_usage(agent.pid), agent_running=agent.poll() is None)
    sys.exit(1 if failures else 0)


main()
