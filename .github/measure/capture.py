import importlib.machinery, importlib.util, sys, time
loader = importlib.machinery.SourceFileLoader("capture", "Apple/AppStore/capture")
spec = importlib.util.spec_from_loader("capture", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)
real = m.run
start = time.monotonic()
def run(*args, timeout=None):
    t = time.monotonic()
    try:
        return real(*args, timeout=timeout)
    finally:
        print(f"PHASE +{t-start:6.1f} {time.monotonic()-t:6.1f}s {' '.join(str(a) for a in args)[:110]}", flush=True)
m.run = run
cap = m.capture
def capture(*a, **k):
    t = time.monotonic()
    r = cap(*a, **k)
    print(f"PHASE +{t-start:6.1f} {time.monotonic()-t:6.1f}s capture() total", flush=True)
    return r
m.capture = capture
m.app_store()
print(f"PHASE total {time.monotonic()-start:.1f}s")
