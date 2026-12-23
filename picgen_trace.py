"""
TEMPORARY picgen tracing / profiling for newgen.  Safe to delete.

What it does
------------
1. Tees ALL terminal output (stdout + stderr, incl. tracebacks and tqdm) into
   logs/picgen_trace.log in real time, every line prefixed with a wall-clock
   time and seconds since process start.  The file is flushed on every line,
   so `tail -f logs/picgen_trace.log` works while generating.
2. Dumps an environment report once (GPU, driver, PCIe link, torch flags,
   package versions, RAM, env vars).
3. Instruments QwenImageEditPlusPipeline.__call__ (picgen):
     - input image count / sizes / modes, prompt, steps, cfg, working area
     - text encoder, encode_prompt, VAE encode, VAE decode, image
       pre/post-processing, every transformer forward (one per step, two per
       step when true CFG is on), and per-block GPU time inside the transformer
       (shows exactly how long each block waits on offload streaming)
     - where every pipeline component currently lives (GPU/CPU) and its dtype
     - peak VRAM
4. While a generation runs, a sampler thread logs (every 0.5 s) GPU util, VRAM,
   clocks, power, temperature, throttle reasons, PCIe RX/TX throughput (if
   `pip install nvidia-ml-py` is present), CPU %, free RAM and process RSS.
5. Prints a per-generation SUMMARY table at the end.

Timing note: instrumented phases call torch.cuda.synchronize() so the numbers
are true GPU times.  This adds a little overhead and removes some async
overlap, so totals can be slightly longer than with tracing off.  Disable with
NEWGEN_TRACE=0.  Per-block timing can be disabled with PICGEN_TRACE_BLOCKS=0.

To remove: delete this file and the lines marked "TEMPORARY picgen tracing"
in app.py.
"""
import atexit
import functools
import os
import re
import subprocess
import sys
import threading
import time

_ENABLED = os.environ.get("NEWGEN_TRACE", "1") != "0"
_TRACE_BLOCKS = os.environ.get("PICGEN_TRACE_BLOCKS", "1") != "0"
_SAMPLE_INTERVAL = float(os.environ.get("PICGEN_TRACE_INTERVAL", "0.5"))
_GPU_INDEX = int(os.environ.get("PICGEN_TRACE_GPU", "0"))

_ECHO = os.environ.get("PICGEN_TRACE_ECHO", "1") != "0"          # [TRACE] lines also to terminal
_ECHO_SAMPLES = os.environ.get("PICGEN_TRACE_ECHO_SAMPLES", "0") == "1"
_ORIG_OUT = None

_T0 = time.time()
_LOCK = threading.RLock()
_FILE = None
PATH = None
_installed = False
_env_reported = False

_GEN = {"id": 0, "t0": None, "last_mark": None, "phases": [], "open": False,
        "tf_calls": 0, "block_first": None, "info": {}}
_SAMPLER = {"stop": None, "thread": None}
_LAST_ACTIVITY = [time.time()]


# ----------------------------------------------------------------------------
# File + tee
# ----------------------------------------------------------------------------
def _stamp():
    now = time.time()
    lt = time.localtime(now)
    return "%02d:%02d:%02d.%03d +%8.3fs" % (
        lt.tm_hour, lt.tm_min, lt.tm_sec, int((now % 1) * 1000), now - _T0)


def _write_line(text, tag=""):
    f = _FILE
    if f is None:
        return
    try:
        with _LOCK:
            f.write("[%s]%s %s\n" % (_stamp(), tag, text))
            f.flush()
        if _ECHO and _ORIG_OUT is not None and (
                "TRACE" in tag or (_ECHO_SAMPLES and "GPU" in tag)):
            _ORIG_OUT.write("[TRACE +%.2fs] %s\n" % (time.time() - _T0, text))
            _ORIG_OUT.flush()
    except Exception:
        pass


class _Tee:
    """Wraps a stream; passes everything through unchanged and logs a
    timestamped copy of each completed line (split on \\n or \\r)."""

    def __init__(self, stream, tag):
        self._s = stream
        self._tag = tag
        self._buf = ""

    def write(self, data):
        try:
            n = self._s.write(data)
        except Exception:
            n = None
        try:
            if isinstance(data, bytes):
                data = data.decode("utf-8", "replace")
            self._buf += data
            if "\n" in self._buf or "\r" in self._buf:
                parts = re.split(r"[\r\n]", self._buf)
                self._buf = parts.pop()          # trailing partial line
                _LAST_ACTIVITY[0] = time.time()
                for p in parts:
                    if p.strip():
                        _write_line(p, self._tag)
        except Exception:
            pass
        return len(data) if n is None else n

    def flush_partial(self):
        if self._buf.strip():
            _write_line(self._buf, self._tag)
        self._buf = ""

    def flush(self):
        try:
            self._s.flush()
        except Exception:
            pass

    def __getattr__(self, name):
        return getattr(self._s, name)


def install(log_dir=None):
    """Start teeing stdout/stderr to the log file. Call as early as possible."""
    global _FILE, PATH, _installed
    if not _ENABLED or _installed:
        return
    try:
        base = log_dir or os.path.join(
            os.path.dirname(os.path.abspath(__file__)), "logs")
        os.makedirs(base, exist_ok=True)
        PATH = os.environ.get("PICGEN_TRACE_FILE") or os.path.join(
            base, "picgen_trace.log")
        _FILE = open(PATH, "a", buffering=1, encoding="utf-8", errors="replace")
        _installed = True
        _FILE.write("\n" + "=" * 100 + "\n")
        _FILE.write("NEW SESSION %s  pid=%s  argv=%s\n" % (
            time.strftime("%Y-%m-%d %H:%M:%S"), os.getpid(), sys.argv))
        _FILE.write("=" * 100 + "\n")
        _FILE.flush()
        global _ORIG_OUT
        _ORIG_OUT = sys.stdout
        sys.stdout = _Tee(sys.stdout, "")
        sys.stderr = _Tee(sys.stderr, " ERR")
        atexit.register(_at_exit)
        print("[trace] logging terminal output to %s" % PATH, flush=True)
    except Exception as e:                      # never break the app
        sys.__stderr__.write("[trace] disabled: %s\n" % e)


def _at_exit():
    for s in (sys.stdout, sys.stderr):
        try:
            s.flush_partial()
        except Exception:
            pass


_FEATURES = {}


def set_feature(name, value, **detail):
    """Record the state of an optimisation (ON/OFF/FALLBACK + why). Printed at
    every generation start so each log shows which changes were really active."""
    _FEATURES[name] = value if not detail else "%s (%s)" % (
        value, ", ".join("%s=%s" % (k, v) for k, v in detail.items()))
    ev("FEATURE %s = %s" % (name, _FEATURES[name]))


def error(where, exc=None):
    """Log an error with the full traceback to the log and the terminal."""
    import traceback
    tb = traceback.format_exc() if exc is not None else ""
    ev("ERROR in %s: %s: %s" % (where, type(exc).__name__ if exc is not None else "-",
                                str(exc)[:500] if exc is not None else ""))
    for line in tb.splitlines():
        if line.strip():
            _write_line(line, " [TRACE-ERR]")      # also echoed to the terminal


def traced(label, detail=None):
    """Decorator: log start/end time, duration and result summary of any function
    (audio engines, RIFE, ffmpeg concat, model activation, ...). Adds a phase to the
    open generation too. Never changes the function's behaviour."""
    def deco(fn):
        @functools.wraps(fn)
        def w(*a, **k):
            if not _installed:
                return fn(*a, **k)
            s = time.perf_counter()
            try:
                det = detail(a, k) if detail else ""
            except Exception:
                det = ""
            ev("FN %s start" % label, args=det or "-")
            try:
                r = fn(*a, **k)
            except BaseException as exc:
                ev("FN %s FAILED after %.2fs" % (label, time.perf_counter() - s))
                error(label, exc)
                raise
            d = (time.perf_counter() - s) * 1000
            try:
                res = "result=%s" % (_shape(r) if hasattr(r, "shape") else
                                     (type(r).__name__ if not isinstance(r, (bool, int, float, str)) else repr(r)[:80]))
            except Exception:
                res = ""
            if _GEN["open"]:
                phase("FN " + label, s, d, res)
            else:
                ev("FN %s done" % label, ms="%.0f" % d, result=res)
            return r
        return w
    return deco


def ev(msg, **kw):
    """Log one event line (key=value pairs appended)."""
    if not _installed:
        return
    _LAST_ACTIVITY[0] = time.time()
    if kw:
        msg = msg + " | " + " ".join("%s=%s" % (k, v) for k, v in kw.items())
    gid = _GEN["id"] if _GEN["open"] else 0
    _write_line(msg, " [TRACE%s]" % (" G%d" % gid if gid else ""))


# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
def _torch():
    try:
        import torch
        return torch
    except Exception:
        return None


def _sync():
    t = _torch()
    try:
        if t is not None and t.cuda.is_available():
            t.cuda.synchronize()
    except Exception:
        pass


def _run(cmd, timeout=6):
    try:
        return subprocess.run(cmd, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except Exception as e:
        return "<%s>" % e


def _gb(n):
    return "%.2fGB" % (n / 1024 ** 3)


def _shape(x):
    try:
        if hasattr(x, "shape"):
            return "%s:%s" % (tuple(x.shape), str(x.dtype).replace("torch.", ""))
        if isinstance(x, (list, tuple)):
            return "[" + ",".join(_shape(i) for i in x[:6]) + ("..." if len(x) > 6 else "") + "]"
    except Exception:
        pass
    return type(x).__name__


def _meminfo():
    out = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":", 1)
                out[k] = int(v.split()[0]) * 1024
    except Exception:
        pass
    return out


def _rss():
    try:
        with open("/proc/self/status") as f:
            for line in f:
                if line.startswith("VmRSS"):
                    return int(line.split()[1]) * 1024
    except Exception:
        pass
    return 0


_cpu_prev = [None]


def _cpu_pct():
    try:
        with open("/proc/stat") as f:
            vals = list(map(int, f.readline().split()[1:8]))
        idle = vals[3] + vals[4]
        total = sum(vals)
        prev = _cpu_prev[0]
        _cpu_prev[0] = (idle, total)
        if prev is None:
            return -1.0
        di, dt = idle - prev[0], total - prev[1]
        return 100.0 * (1 - di / dt) if dt > 0 else -1.0
    except Exception:
        return -1.0


# ----------------------------------------------------------------------------
# Environment report (once)
# ----------------------------------------------------------------------------
def env_report():
    global _env_reported
    if _env_reported or not _installed:
        return
    _env_reported = True
    ev("=== ENVIRONMENT REPORT ===")
    t = _torch()
    try:
        import platform
        ev("python", version=platform.python_version(), platform=platform.platform())
    except Exception:
        pass
    try:
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    ev("cpu", model=line.split(":", 1)[1].strip(), threads=os.cpu_count())
                    break
    except Exception:
        ev("cpu", threads=os.cpu_count())
    mi = _meminfo()
    if mi:
        ev("ram", total=_gb(mi.get("MemTotal", 0)), available=_gb(mi.get("MemAvailable", 0)),
           swap_total=_gb(mi.get("SwapTotal", 0)))
    try:
        from importlib import metadata
        vers = {}
        for p in ("torch", "diffusers", "transformers", "accelerate", "gradio",
                  "safetensors", "peft", "triton", "flash_attn", "xformers",
                  "sageattention", "nvidia-ml-py", "pynvml", "psutil", "optimum-quanto",
                  "torchao", "bitsandbytes"):
            try:
                vers[p] = metadata.version(p)
            except Exception:
                pass
        ev("packages", **vers)
    except Exception:
        pass
    if t is not None:
        try:
            ev("torch", version=t.__version__, cuda=t.version.cuda,
               cudnn=t.backends.cudnn.version(), available=t.cuda.is_available())
            if t.cuda.is_available():
                p = t.cuda.get_device_properties(_GPU_INDEX)
                ev("gpu", name=p.name, capability="%d.%d" % (p.major, p.minor),
                   total_vram=_gb(p.total_memory), sm_count=p.multi_processor_count)
                free, total = t.cuda.mem_get_info(_GPU_INDEX)
                ev("vram_now", free=_gb(free), total=_gb(total),
                   used_by_others_or_us=_gb(total - free))
            ev("torch_flags",
               cudnn_benchmark=t.backends.cudnn.benchmark,
               matmul_tf32=t.backends.cuda.matmul.allow_tf32,
               cudnn_tf32=t.backends.cudnn.allow_tf32,
               float32_matmul_precision=t.get_float32_matmul_precision(),
               bf16_reduced_prec_reduction=getattr(
                   t.backends.cuda.matmul, "allow_bf16_reduced_precision_reduction", "n/a"),
               sdp_flash=t.backends.cuda.flash_sdp_enabled(),
               sdp_mem_efficient=t.backends.cuda.mem_efficient_sdp_enabled(),
               sdp_math=t.backends.cuda.math_sdp_enabled(),
               sdp_cudnn=getattr(t.backends.cuda, "cudnn_sdp_enabled", lambda: "n/a")())
        except Exception as e:
            ev("torch_flags_error", err=e)
    smi = _run(["nvidia-smi", "--query-gpu=name,driver_version,persistence_mode,"
                "pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,"
                "pcie.link.width.max,clocks.max.sm,clocks.max.mem,power.limit,"
                "memory.total,memory.used", "--format=csv"])
    for line in smi.splitlines():
        ev("nvidia-smi", row=line)
    apps = _run(["nvidia-smi", "--query-compute-apps=pid,process_name,used_memory",
                 "--format=csv,noheader"])
    ev("gpu_compute_processes", rows=apps.replace("\n", " ; ") or "none")
    gfx = _run(["bash", "-c", "nvidia-smi | sed -n '/Processes/,$p' | head -30"])
    if gfx:
        for line in gfx.splitlines():
            ev("nvidia-smi-procs", row=line.strip())
    envs = {k: v for k, v in os.environ.items()
            if k.startswith(("PICGEN", "NEWGEN", "PYTORCH_", "CUDA_", "OMP_", "TORCH"))}
    ev("env_vars", **envs)
    ev("=== END ENVIRONMENT REPORT ===")


# ----------------------------------------------------------------------------
# GPU / host sampler (runs only while a generation is active)
# ----------------------------------------------------------------------------
def _sampler_loop(stop):
    nvml = None
    handle = None
    try:
        import pynvml as nvml  # nvidia-ml-py
        nvml.nvmlInit()
        handle = nvml.nvmlDeviceGetHandleByIndex(_GPU_INDEX)
    except Exception:
        nvml = None
    t = _torch()
    _cpu_pct()
    while not stop.wait(_SAMPLE_INTERVAL):
        if time.time() - _LAST_ACTIVITY[0] > 180:       # idle / aborted -> stop
            break
        parts = []
        try:
            if nvml is not None:
                u = nvml.nvmlDeviceGetUtilizationRates(handle)
                m = nvml.nvmlDeviceGetMemoryInfo(handle)
                sm = nvml.nvmlDeviceGetClockInfo(handle, nvml.NVML_CLOCK_SM)
                mem = nvml.nvmlDeviceGetClockInfo(handle, nvml.NVML_CLOCK_MEM)
                pw = nvml.nvmlDeviceGetPowerUsage(handle) / 1000.0
                tp = nvml.nvmlDeviceGetTemperature(handle, nvml.NVML_TEMPERATURE_GPU)
                parts.append("gpu_util=%d%% memctl_util=%d%% vram_used=%s sm=%dMHz mem=%dMHz power=%.0fW temp=%dC" % (
                    u.gpu, u.memory, _gb(m.used), sm, mem, pw, tp))
                try:
                    rx = nvml.nvmlDeviceGetPcieThroughput(handle, nvml.NVML_PCIE_UTIL_RX_BYTES)
                    tx = nvml.nvmlDeviceGetPcieThroughput(handle, nvml.NVML_PCIE_UTIL_TX_BYTES)
                    parts.append("pcie_h2d=%.1fGB/s pcie_d2h=%.1fGB/s" % (rx / 1e6, tx / 1e6))
                except Exception:
                    pass
                try:
                    fn = getattr(nvml, "nvmlDeviceGetCurrentClocksEventReasons", None) or \
                        getattr(nvml, "nvmlDeviceGetCurrentClocksThrottleReasons")
                    parts.append("throttle=0x%x" % fn(handle))
                except Exception:
                    pass
            else:
                q = _run(["nvidia-smi", "--query-gpu=utilization.gpu,memory.used,clocks.sm,"
                          "power.draw,temperature.gpu,pcie.link.gen.current,pcie.link.width.current",
                          "--format=csv,noheader,nounits", "-i", str(_GPU_INDEX)], timeout=3)
                parts.append("smi=" + q.replace("\n", " "))
        except Exception as e:
            parts.append("nvml_err=%s" % e)
        try:
            if t is not None and t.cuda.is_available():
                parts.append("torch_alloc=%s torch_reserved=%s" % (
                    _gb(t.cuda.memory_allocated(_GPU_INDEX)),
                    _gb(t.cuda.memory_reserved(_GPU_INDEX))))
        except Exception:
            pass
        mi = _meminfo()
        parts.append("cpu=%.0f%% ram_avail=%s rss=%s" % (
            _cpu_pct(), _gb(mi.get("MemAvailable", 0)), _gb(_rss())))
        _write_line("SAMPLE " + " ".join(parts), " [GPU]")
    try:
        if nvml is not None:
            nvml.nvmlShutdown()
    except Exception:
        pass


def _start_sampler():
    _stop_sampler()
    stop = threading.Event()
    th = threading.Thread(target=_sampler_loop, args=(stop,), daemon=True)
    _SAMPLER["stop"], _SAMPLER["thread"] = stop, th
    th.start()


def _stop_sampler():
    if _SAMPLER["stop"] is not None:
        _SAMPLER["stop"].set()
    _SAMPLER["stop"] = None


# ----------------------------------------------------------------------------
# Generation scope (called from app.py infer())
# ----------------------------------------------------------------------------
def gen_begin(**info):
    if not _installed:
        return
    if _GEN["open"]:
        ev("previous generation never finished (error/cancel?)", gen=_GEN["id"])
        _GEN["open"] = False
    env_report()
    _GEN.update(id=_GEN["id"] + 1, t0=time.perf_counter(), last_mark=time.perf_counter(),
                phases=[], open=True, tf_calls=0, block_first=None, info=dict(info))
    ev("#" * 20 + " GENERATION %d START " % _GEN["id"] + "#" * 20)
    ev("gen_params", **info)
    if _FEATURES:
        ev("active_features", **{k.replace(" ", "_"): v for k, v in _FEATURES.items()})
    _start_sampler()


def mark(label, **kw):
    """Checkpoint: logs seconds since generation start and since previous mark."""
    if not _installed or not _GEN["open"]:
        return
    now = time.perf_counter()
    since = (now - _GEN["last_mark"]) * 1000
    total = (now - _GEN["t0"]) * 1000
    _GEN["last_mark"] = now
    _GEN["phases"].append(("MARK  " + label, total - since, since, ""))
    ev("MARK %s" % label, step_ms="%.0f" % since, since_start_ms="%.0f" % total, **kw)


def phase(label, start_perf, dur_ms, detail=""):
    if not _GEN["open"]:
        return
    off = (start_perf - _GEN["t0"]) * 1000
    _GEN["phases"].append((label, off, dur_ms, detail))
    ev("PHASE %s" % label, ms="%.1f" % dur_ms, at_ms="%.0f" % off, detail=detail or "-")


def gen_end(**info):
    if not _installed or not _GEN["open"]:
        return
    total = (time.perf_counter() - _GEN["t0"]) * 1000
    _GEN["open"] = False
    gid = _GEN["id"]
    ev("=" * 20 + " GENERATION %d SUMMARY " % gid + "=" * 20)
    ev("total_ms", value="%.0f" % total, **info)
    real = [p for p in _GEN["phases"] if not p[0].startswith("MARK")]

    def _union(iv):
        iv = sorted(iv)
        tot, cur_s, cur_e = 0.0, None, None
        for s, e in iv:
            if cur_e is None or s > cur_e:
                if cur_e is not None:
                    tot += cur_e - cur_s
                cur_s, cur_e = s, e
            else:
                cur_e = max(cur_e, e)
        if cur_e is not None:
            tot += cur_e - cur_s
        return tot

    # self time = duration minus time covered by phases nested inside it
    agg = {}
    for label, off, dur, detail in real:
        end = off + dur
        kids = [(o, o + d) for l2, o, d, _ in real
                if (l2, o, d) != (label, off, dur) and o >= off - 0.5 and o + d <= end + 0.5
                and d < dur]
        self_ms = dur - _union(kids)
        key = re.sub(r"#\d+", "", label)
        a = agg.setdefault(key, [0, 0.0, 0.0])
        a[0] += 1
        a[1] += dur
        a[2] += self_ms
    ev("  (ms = inclusive of nested phases; self_ms = time not explained by a nested phase)")
    for key, (n, ms, sms) in sorted(agg.items(), key=lambda kv: -kv[1][2]):
        ev("  phase_total", name=key, calls=n, ms="%.0f" % ms, self_ms="%.0f" % sms,
           pct_of_gen="%.1f%%" % (100.0 * ms / total if total else 0))
    pipe_tot = [p for p in real if p[0] == "PIPELINE_CALL total"]
    if pipe_tot:
        o, d = pipe_tot[0][1], pipe_tot[0][2]
        inner = [(p[1], p[1] + p[2]) for p in real
                 if p[0] != "PIPELINE_CALL total" and p[1] >= o - 0.5 and p[1] + p[2] <= o + d + 0.5]
        ev("  pipeline_unattributed", ms="%.0f" % (d - _union(inner)),
           note="inside pipeline call but not in any timed phase (python overhead, latent prep, etc)")
    marks = [p for p in _GEN["phases"] if p[0].startswith("MARK")]
    ev("  gen_outside_pipeline", ms="%.0f" % (total - (pipe_tot[0][2] if pipe_tot else 0)),
       note="activate_pic, input decode, cache lookup, face step, PNG save")
    ev("  timeline (chronological):")
    for label, off, dur, detail in _GEN["phases"]:
        ev("   %-34s at=%8.0fms  dur=%8.0fms  %s" % (label, off, dur, detail))
    ev("=" * 20 + " END GENERATION %d " % gid + "=" * 20)
    _stop_sampler()


# ----------------------------------------------------------------------------
# Pipeline instrumentation
# ----------------------------------------------------------------------------
def _describe_images(images):
    out = []
    try:
        if images is None:
            return "none"
        if not isinstance(images, (list, tuple)):
            images = [images]
        for i, im in enumerate(images):
            if hasattr(im, "size") and hasattr(im, "mode"):
                w, h = im.size
                out.append("img%d=%dx%d(%s,%.2fMP)" % (i + 1, w, h, im.mode, w * h / 1e6))
            else:
                out.append("img%d=%s" % (i + 1, _shape(im)))
    except Exception as e:
        out.append("err=%s" % e)
    return " ".join(out)


def _timed_method(owner, name, label, detail_fn=None):
    orig = getattr(owner, name, None)
    if orig is None or getattr(orig, "_pt_wrapped", False):
        return

    @functools.wraps(orig)
    def wrapper(*a, **k):
        if not _GEN["open"]:
            return orig(*a, **k)
        _sync()
        s = time.perf_counter()
        r = orig(*a, **k)
        _sync()
        d = (time.perf_counter() - s) * 1000
        try:
            det = detail_fn(a, k, r) if detail_fn else ""
        except Exception:
            det = ""
        phase(label, s, d, det)
        return r

    wrapper._pt_wrapped = True
    try:
        setattr(owner, name, wrapper)
    except Exception:
        pass


def _component_report(pipe):
    t = _torch()
    rows = []
    for attr in ("transformer", "text_encoder", "vae"):
        comp = getattr(pipe, attr, None)
        if comp is None or not hasattr(comp, "parameters"):
            continue
        by = {}
        for p in comp.parameters():
            key = "%s/%s" % (str(p.dtype).replace("torch.", ""), p.device.type)
            by[key] = by.get(key, 0) + p.numel() * p.element_size()
        rows.append("%s{%s}" % (attr, ", ".join("%s=%s" % (k, _gb(v)) for k, v in by.items())))
    blocks = getattr(getattr(pipe, "transformer", None), "transformer_blocks", None)
    if blocks is not None:
        on_gpu = 0
        for b in blocks:
            try:
                if next(b.parameters()).device.type == "cuda":
                    on_gpu += 1
            except StopIteration:
                pass
        rows.append("transformer_blocks_on_gpu=%d/%d" % (on_gpu, len(blocks)))
    ev("PIPE_STATE", detail=" ".join(rows))


def _ensure_hooks(pipe):
    if getattr(pipe, "_pt_hooked", False):
        return
    pipe._pt_hooked = True
    t = _torch()

    # --- transformer(s): one forward per denoise step (x2 with true CFG).
    # Wan 2.2 has two experts (transformer = high noise, transformer_2 = low noise).
    def _hook_one(tr, label):
        def tf_pre(mod, args, kwargs):
            if not _GEN["open"]:
                return
            _sync()
            mod._pt_s = time.perf_counter()
            _GEN["tf_calls"] += 1
            mod._pt_n = _GEN["tf_calls"]
            mod._pt_blk = []

        def tf_post(mod, args, kwargs, out):
            if not _GEN["open"] or not hasattr(mod, "_pt_s"):
                return
            _sync()
            d = (time.perf_counter() - mod._pt_s) * 1000
            hs = kwargs.get("hidden_states", args[0] if args else None)
            eh = kwargs.get("encoder_hidden_states")
            det = "hidden_states=%s encoder_hidden_states=%s img_shapes=%s timestep=%s" % (
                _shape(hs), _shape(eh), str(kwargs.get("img_shapes"))[:200],
                _shape(kwargs.get("timestep")))
            blk = getattr(mod, "_pt_blk", [])
            if blk:
                try:
                    ms = [s.elapsed_time(e) for s, e in blk]
                    tot = sum(ms)
                    det += " blocks=%d block_sum=%.0fms mean=%.1fms max=%.1fms(idx %d) min=%.1fms" % (
                        len(ms), tot, tot / len(ms), max(ms), ms.index(max(ms)), min(ms))
                    if _GEN["block_first"] is None:
                        _GEN["block_first"] = ms
                        ev("BLOCK_MS first transformer call (idx:ms)",
                           values=" ".join("%d:%.0f" % (i, v) for i, v in enumerate(ms)))
                except Exception as e:
                    det += " block_err=%s" % e
            phase("%s #%d" % (label, mod._pt_n), mod._pt_s, d, det)

        try:
            tr.register_forward_pre_hook(tf_pre, with_kwargs=True)
            tr.register_forward_hook(tf_post, with_kwargs=True)
        except Exception as e:
            ev("hook transformer failed", err=e)

        # per-block GPU time (CUDA events). Includes any wait for offloaded
        # weights to arrive, so slow blocks == streaming stalls.
        blocks = getattr(tr, "transformer_blocks", None) or getattr(tr, "blocks", None)
        if _TRACE_BLOCKS and blocks is not None and t is not None:
            def mk(idx):
                def bpre(mod, args, kwargs):
                    if not _GEN["open"] or not hasattr(tr, "_pt_blk"):
                        return
                    s = t.cuda.Event(enable_timing=True)
                    s.record()
                    mod._pt_ev = s

                def bpost(mod, args, kwargs, out):
                    s = getattr(mod, "_pt_ev", None)
                    if s is None or not hasattr(tr, "_pt_blk"):
                        return
                    e = t.cuda.Event(enable_timing=True)
                    e.record()
                    tr._pt_blk.append((s, e))
                    mod._pt_ev = None
                return bpre, bpost
            for i, b in enumerate(blocks):
                try:
                    pre, post = mk(i)
                    b.register_forward_pre_hook(pre, with_kwargs=True)
                    b.register_forward_hook(post, with_kwargs=True)
                except Exception:
                    break

    for _attr, _lab in (("transformer", "transformer_forward"),
                        ("transformer_2", "transformer2_forward")):
        _t = getattr(pipe, _attr, None)
        if _t is not None:
            try:
                _hook_one(_t, _lab)
            except Exception as e:
                ev("hook %s failed" % _attr, err=e)
    tr = getattr(pipe, "transformer", None)

    # --- text encoder (Qwen2.5-VL / UMT5): includes weight streaming if offloaded
    te = getattr(pipe, "text_encoder", None)
    if te is not None:
        def te_pre(mod, args, kwargs):
            if not _GEN["open"]:
                return
            _sync()
            mod._pt_s = time.perf_counter()
            mod._pt_det = "input_ids=%s pixel_values=%s image_grid_thw=%s" % (
                _shape(kwargs.get("input_ids")), _shape(kwargs.get("pixel_values")),
                _shape(kwargs.get("image_grid_thw")))

        def te_post(mod, args, kwargs, out):
            if not _GEN["open"] or not hasattr(mod, "_pt_s"):
                return
            _sync()
            phase("text_encoder_forward", mod._pt_s,
                  (time.perf_counter() - mod._pt_s) * 1000, mod._pt_det)
        try:
            te.register_forward_pre_hook(te_pre, with_kwargs=True)
            te.register_forward_hook(te_post, with_kwargs=True)
        except Exception as e:
            ev("hook text_encoder failed", err=e)

    vae = getattr(pipe, "vae", None)
    if vae is not None:
        _timed_method(vae, "encode", "vae_encode",
                      lambda a, k, r: "in=%s" % _shape(a[0] if a else k.get("x")))
        _timed_method(vae, "decode", "vae_decode",
                      lambda a, k, r: "in=%s" % _shape(a[0] if a else k.get("z")))
    ip = getattr(pipe, "image_processor", None)
    if ip is not None:
        _timed_method(ip, "preprocess", "image_preprocess",
                      lambda a, k, r: "in=%s" % _describe_images(a[0] if a else k.get("image")))
        _timed_method(ip, "postprocess", "image_postprocess",
                      lambda a, k, r: "out=%s" % _describe_images(r))
        _timed_method(ip, "resize", "image_resize(cpu/PIL)",
                      lambda a, k, r: "in=%s -> out=%s (target h=%s w=%s)" % (
                          _describe_images(a[0] if a else k.get("image")), _describe_images(r),
                          a[1] if len(a) > 1 else k.get("height"),
                          a[2] if len(a) > 2 else k.get("width")))
    # Wan video pipeline pre/post processing
    vp = getattr(pipe, "video_processor", None)
    if vp is not None:
        _timed_method(vp, "preprocess", "video_preprocess",
                      lambda a, k, r: "in=%s out=%s" % (_describe_images(a[0] if a else k.get("video")), _shape(r)))
        _timed_method(vp, "postprocess_video", "video_postprocess",
                      lambda a, k, r: "out=%s" % _shape(r))
    _timed_method(pipe, "_get_t5_prompt_embeds", "t5_prompt_embeds")
    _timed_method(pipe, "encode_image", "encode_image (CLIP)")
    ie = getattr(pipe, "image_encoder", None)
    if ie is not None:
        def ie_pre(mod, args, kwargs):
            if _GEN["open"]:
                _sync()
                mod._pt_s = time.perf_counter()

        def ie_post(mod, args, kwargs, out):
            if _GEN["open"] and hasattr(mod, "_pt_s"):
                _sync()
                phase("image_encoder_forward", mod._pt_s, (time.perf_counter() - mod._pt_s) * 1000)
        try:
            ie.register_forward_pre_hook(ie_pre, with_kwargs=True)
            ie.register_forward_hook(ie_post, with_kwargs=True)
        except Exception as e:
            ev("hook image_encoder failed", err=e)
    # other pipeline stages, each timed on its own
    _timed_method(pipe, "_get_qwen_prompt_embeds", "qwen_prompt_embeds (tokenize+VL encoder)")
    _timed_method(pipe, "prepare_latents", "prepare_latents (incl. VAE encode of inputs)",
                  lambda a, k, r: "out=%s" % _shape(r))
    _timed_method(pipe, "_encode_vae_image", "_encode_vae_image",
                  lambda a, k, r: "in=%s out=%s" % (_shape(a[0] if a else None), _shape(r)))
    sch = getattr(pipe, "scheduler", None)
    if sch is not None:
        _timed_method(sch, "step", "scheduler_step")
        _timed_method(sch, "set_timesteps", "scheduler_set_timesteps")
    ev("pipeline hooks installed", transformer=tr is not None, text_encoder=te is not None,
       vae=vae is not None, block_timing=_TRACE_BLOCKS)


def install_pipeline(cls):
    """Wrap the picgen pipeline class __call__ (call once after import)."""
    if not _installed or getattr(cls.__call__, "_pt_wrapped", False):
        return
    orig = cls.__call__

    @functools.wraps(orig)
    def wrapped(self, *a, **k):
        try:
            _ensure_hooks(self)
        except Exception as e:
            ev("ensure_hooks failed", err=e)
        t = _torch()
        opened = _GEN["open"]
        try:
            images = k.get("image", a[0] if a else None)
            mod = sys.modules.get(cls.__module__)
            call_info = dict(
                pipeline=cls.__name__,
                inputs=_describe_images(images),
                last_image=_describe_images(k.get("last_image")) if k.get("last_image") is not None else None,
                prompt_chars=len(str(k.get("prompt", ""))),
                negative_prompt=repr(str(k.get("negative_prompt"))[:40]),
                steps=k.get("num_inference_steps"),
                true_cfg_scale=k.get("true_cfg_scale"),
                guidance_scale=k.get("guidance_scale"),
                guidance_scale_2=k.get("guidance_scale_2"),
                height=k.get("height"), width=k.get("width"),
                num_frames=k.get("num_frames"),
                num_images_per_prompt=k.get("num_images_per_prompt"),
                output_type=k.get("output_type"))
            for _gname in ("VAE_IMAGE_SIZE", "CONDITION_IMAGE_SIZE"):
                if hasattr(mod, _gname):
                    call_info[_gname] = getattr(mod, _gname)
            try:
                call_info["boundary_ratio"] = getattr(self.config, "boundary_ratio", None)
            except Exception:
                pass
            ev("PIPELINE_CALL start", **{kk: vv for kk, vv in call_info.items() if vv is not None})
            _component_report(self)
            if t is not None and t.cuda.is_available():
                t.cuda.reset_peak_memory_stats()
                free, total = t.cuda.mem_get_info()
                ev("vram_before_pipeline", free=_gb(free), total=_gb(total),
                   allocated=_gb(t.cuda.memory_allocated()))
        except Exception as e:
            ev("pre-call report failed", err=e)

        # Time encode_prompt (the app may have swapped in its cache wrapper).
        real_encode = getattr(self, "encode_prompt", None)
        if real_encode is not None:
            def timed_encode(*ea, **ek):
                _sync()
                s = time.perf_counter()
                r = real_encode(*ea, **ek)
                _sync()
                phase("encode_prompt (incl. cache lookup)", s,
                      (time.perf_counter() - s) * 1000,
                      "out=%s" % (_shape(r[0]) if isinstance(r, (tuple, list)) and r else "?"))
                return r
            self.encode_prompt = timed_encode

        # Log every torchvision resize (the local pipeline resizes inputs inline
        # on the GPU): shows each input image's size and the size it becomes.
        tf_mod = tf_orig = None
        try:
            import torchvision.transforms.functional as tf_mod
            tf_orig = tf_mod.resize

            def tf_resize(img, size, *ra, **rk):
                _sync()
                rs = time.perf_counter()
                r = tf_orig(img, size, *ra, **rk)
                _sync()
                phase("gpu_resize (torchvision)", rs, (time.perf_counter() - rs) * 1000,
                      "in=%s -> out=%s requested_hw=%s" % (_shape(img), _shape(r), size))
                return r
            tf_mod.resize = tf_resize
        except Exception:
            tf_mod = None

        _sync()
        s = time.perf_counter()
        try:
            return orig(self, *a, **k)
        except BaseException as _exc:
            error("PIPELINE_CALL failed (%s)" % cls.__name__, _exc)
            raise
        finally:
            if tf_mod is not None and tf_orig is not None:
                try:
                    tf_mod.resize = tf_orig
                except Exception:
                    pass
            try:
                _sync()
                d = (time.perf_counter() - s) * 1000
                phase("PIPELINE_CALL total", s, d)
                if t is not None and t.cuda.is_available():
                    ev("vram_after_pipeline",
                       peak_allocated=_gb(t.cuda.max_memory_allocated()),
                       peak_reserved=_gb(t.cuda.max_memory_reserved()))
            except Exception:
                pass
            if real_encode is not None:
                try:
                    self.encode_prompt = real_encode
                except Exception:
                    pass

    wrapped._pt_wrapped = True
    cls.__call__ = wrapped
    ev("pipeline class instrumented", cls=cls.__name__, module=cls.__module__)
