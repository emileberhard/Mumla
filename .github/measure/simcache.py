import importlib.machinery, importlib.util, subprocess, time, os
from pathlib import Path
loader = importlib.machinery.SourceFileLoader("capture", "Apple/AppStore/capture")
spec = importlib.util.spec_from_loader("capture", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)
start = time.monotonic()
def timed(label, f, *a, **k):
    t = time.monotonic()
    r = f(*a, **k)
    print(f"PHASE +{t-start:6.1f} {time.monotonic()-t:6.1f}s {label}", flush=True)
    return r
def sh(cmd):
    r = subprocess.run(cmd, shell=True, text=True, capture_output=True)
    print(f"$ {cmd}\n{(r.stdout+r.stderr)[-1500:]}", flush=True)
def round_(name, udid, bundle):
    timed(name + " bootstatus", m.run, "xcrun", "simctl", "bootstatus", udid, "-b")
    timed(name + " install", m.run, "xcrun", "simctl", "install", udid, m.APP)
    timed(name + " appearance", m.run, "xcrun", "simctl", "ui", udid, "appearance", "light")
    timed(name + " capture", m.capture, udid, bundle, m.ROOT / ".local/x" / name, m.APP_STORE_SCREENS, appearance="light", locale="en-US", timeout=300)
sh("uptime; ls ~/Library/Developer/CoreSimulator/Devices | wc -l")
bundle = timed("build", m.build)
device = "iPhone 18 Pro"
udid = timed("create", m.run, "xcrun", "simctl", "create", "Mumla Screenshots", device, m.latest_runtime([device]))
round_("fresh", udid, bundle)
sh("uptime; ps -axo pcpu,comm -r | head -12")
timed("shutdown", m.run, "xcrun", "simctl", "shutdown", udid)
d = Path.home() / "Library/Developer/CoreSimulator/Devices"
sh(f"du -sh {d/udid}; du -sh {d/udid}/data/* {d/udid}/data/Library/* | sort -h | tail -12")
timed("pack", sh, f"tar -C {d} -cf - {udid} | zstd -T0 -3 -q -o $RUNNER_TEMP/sim.tzst; ls -lh $RUNNER_TEMP/sim.tzst")
timed("delete", m.run, "xcrun", "simctl", "delete", udid)
timed("restore", sh, f"killall -9 com.apple.CoreSimulator.CoreSimulatorService; zstd -dc $RUNNER_TEMP/sim.tzst | tar -C {d} -xf -; killall -9 com.apple.CoreSimulator.CoreSimulatorService; sleep 1; xcrun simctl list devices | grep {udid}")
round_("restored", udid, bundle)
sh("uptime")
