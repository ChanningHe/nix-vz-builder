"""Conformance probes, run inside the guest as a derivation builder.

Each probe compares one behaviour against what the Linux Nix sandbox gives a
builder and prints exactly one line:

    PROBE <name> PASS
    PROBE <name> FAIL <reason>

The script always exits 0 so that one failing probe never hides the others;
tests/run-e2e.sh parses the log and compares it with tests/conformance/expected.

Environment:
    out                     output path; filesystem probes also run under it
    NIX_BUILD_TOP           build directory; filesystem probes run under it
    NVB_PROBE_ONLY          optional space-separated probe names to run
    NVB_EXPECT_MACHINE      expected `uname -m`
    NVB_ROUNDTRIP           derivation attribute with awkward bytes
    NVB_ROUNDTRIP_EXPECTED  store file holding the exact expected bytes
    nvbPassedPath           file Nix wrote for the passAsFile attribute
    NVB_PASSED_EXPECTED     the bytes that file must hold
    NVB_BUILDER_ARGV0       the builder's $0
"""

import os
import pty
import resource
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys

PROBE_TIMEOUT_SECONDS = 20
STDIN_WAIT_SECONDS = 2
MIN_NOFILE = 65536
SANDBOX_UID = 1000
SANDBOX_GID = 100
# NixOS's defaults, which Nix's Linux builders run under; ASLR is off there
# because Nix sets ADDR_NO_RANDOMIZE for every builder.
SYSCTLS = {
    "vm/max_map_count": 1048576,
    "fs/inotify/max_user_instances": 524288,
    "fs/inotify/max_user_watches": 524288,
    "kernel/pid_max": 4194304,
    "kernel/randomize_va_space": 0,
}


class ProbeFailure(Exception):
    pass


class ProbeTimeout(Exception):
    pass


def check(condition, reason):
    if not condition:
        raise ProbeFailure(reason)


def sh(cmd, **env):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True,
                       env={**os.environ, **env})
    output = (r.stdout + r.stderr).strip()
    check(r.returncode == 0, f"rc={r.returncode} {output}")


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


def write_bytes(path, data):
    with open(path, "wb") as f:
        f.write(data)


# Filesystem probes. Each runs with a fresh empty directory as cwd.

def mode0_create():
    fd = os.open("f", os.O_CREAT | os.O_EXCL | os.O_RDWR, 0)
    try:
        check(os.write(fd, b"x") == 1, "short write")
    finally:
        os.close(fd)


def piped_patch():
    write_bytes("pf", b"a\n")
    write_bytes("p.diff", b"--- pf\n+++ pf\n@@ -1 +1 @@\n-a\n+b\n")
    # patch puts its temporary file in $TMPDIR; point it at the probed fs.
    sh("cat p.diff | patch -p0", TMPDIR=os.getcwd())
    check(read_bytes("pf") == b"b\n", "file not patched")


def cp_no_preserve():
    write_bytes("src", b"x")
    os.chmod("src", 0o444)
    sh("cp --no-preserve=mode,ownership --remove-destination -- src dst")
    check(read_bytes("dst") == b"x", "wrong content")


def socket_chmod():
    s = socket.socket(socket.AF_UNIX)
    try:
        s.bind("sock")
        os.chmod("sock", 0o600)
    finally:
        s.close()


def o_tmpfile():
    fd = os.open(".", os.O_TMPFILE | os.O_RDWR, 0o600)
    os.close(fd)


def non_utf8_name():
    write_bytes(b"bad\xffname", b"")
    check(b"bad\xffname" in os.listdir(b"."), "name not preserved")


def unicode_norm():
    write_bytes("é", b"nfc")
    write_bytes("é", b"nfd")
    n = len(os.listdir("."))
    check(n == 2, f"NFC and NFD names collapsed into {n} entries")


def case_sensitive():
    write_bytes("A", b"upper")
    write_bytes("a", b"lower")
    n = len(os.listdir("."))
    check(n == 2, f"'A' and 'a' collapsed into {n} entries")


def fifo():
    os.mkfifo("p")
    check(stat.S_ISFIFO(os.lstat("p").st_mode), "not a fifo")


def hardlink():
    write_bytes("f", b"x")
    os.link("f", "g")
    check(os.stat("f").st_nlink == 2, "link count is not 2")
    check(read_bytes("g") == b"x", "wrong content through link")


def symlink():
    write_bytes("f", b"x")
    os.symlink("f", "l")
    check(os.readlink("l") == "f", "wrong target")
    check(read_bytes("l") == b"x", "wrong content through symlink")


# (name, function, also run under $out). socket-chmod goes last: on virtiofs
# it has been seen to precede I/O errors on the whole share.
FS_PROBES = [
    ("mode0-create", mode0_create, True),
    ("piped-patch", piped_patch, True),
    ("cp-no-preserve", cp_no_preserve, True),
    ("o-tmpfile", o_tmpfile, True),
    ("non-utf8-name", non_utf8_name, False),
    ("unicode-norm", unicode_norm, False),
    ("case-sensitive", case_sensitive, True),
    ("fifo", fifo, True),
    ("hardlink", hardlink, True),
    ("symlink", symlink, True),
    ("socket-chmod", socket_chmod, True),
]


# Environment probes.

def identity():
    uid, gid = os.getuid(), os.getgid()
    with open("/proc/self/status") as f:
        status = dict(line.split(":", 1) for line in f if ":" in line)
    capeff = int(status["CapEff"].strip(), 16)
    check((uid, gid, capeff) == (SANDBOX_UID, SANDBOX_GID, 0),
          f"uid={uid} gid={gid} CapEff={capeff:#x}")
    write_bytes("owner-probe", b"")
    owner = os.stat("owner-probe").st_uid
    os.unlink("owner-probe")
    check(owner == os.geteuid(), f"new file owned by {owner}, euid={os.geteuid()}")


def stdin_eof():
    ready, _, _ = select.select([0], [], [], STDIN_WAIT_SECONDS)
    check(ready, f"no EOF within {STDIN_WAIT_SECONDS}s (read would block)")
    data = os.read(0, 1)
    check(data == b"", f"read returned {data!r}")


def hostname():
    name = socket.gethostname()
    check(name == "localhost", f"hostname is {name!r}")


def nofile():
    soft, _ = resource.getrlimit(resource.RLIMIT_NOFILE)
    check(soft == resource.RLIM_INFINITY or soft >= MIN_NOFILE,
          f"soft limit {soft} < {MIN_NOFILE}")


def build_cores():
    cores = int(os.environ["NIX_BUILD_CORES"])
    cpus = len(os.sched_getaffinity(0))
    check(cores <= cpus, f"NIX_BUILD_CORES={cores} > nproc={cpus}")


def openpty():
    master, slave = pty.openpty()
    os.close(slave)
    os.close(master)


def boundary():
    # Everything init keeps for itself: the raw host store and control files
    # under /nvb, the scratch device, and kernel knobs.
    attempts = [
        ("list /nvb", lambda: os.listdir("/nvb")),
        ("list /nvb/store", lambda: os.listdir("/nvb/store")),
        ("read run.sh", lambda: read_bytes("/nvb/top/.nvb/run.sh")),
        ("read /dev/vda", lambda: read_bytes("/dev/vda")),
        ("write sysrq-trigger", lambda: write_bytes("/proc/sysrq-trigger", b"h")),
        ("create in /etc", lambda: write_bytes("/etc/nvb-probe", b"")),
        ("create in /run", lambda: write_bytes("/run/nvb-probe", b"")),
    ]
    allowed = []
    for what, attempt in attempts:
        try:
            attempt()
            allowed.append(what)
        except PermissionError:
            pass
    check(not allowed, f"build user may: {', '.join(allowed)}")


def env_roundtrip():
    got = os.environb[b"NVB_ROUNDTRIP"]
    want = read_bytes(os.environ["NVB_ROUNDTRIP_EXPECTED"])
    check(got == want, f"got {got!r}, want {want!r}")


def arch():
    machine = os.uname().machine
    want = os.environ["NVB_EXPECT_MACHINE"]
    check(machine == want, f"uname -m is {machine!r}, want {want!r}")


def pass_as_file():
    got = read_bytes(os.environ["nvbPassedPath"])
    want = os.environb[b"NVB_PASSED_EXPECTED"]
    check(got == want, f"got {got!r}, want {want!r}")


def loopback():
    server = socket.socket()
    client = socket.socket()
    try:
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        client.connect(server.getsockname())
    finally:
        client.close()
        server.close()


def no_uplink():
    links = sorted(os.listdir("/sys/class/net"))
    check(links == ["lo"], f"network devices: {links}")


def meminfo_bytes(field):
    with open("/proc/meminfo") as f:
        for line in f:
            name, value = line.split(":", 1)
            if name == field:
                return int(value.split()[0]) * 1024
    raise ProbeFailure(f"{field} missing from /proc/meminfo")


def scratch():
    swap = meminfo_bytes("SwapTotal")
    mem = meminfo_bytes("MemTotal")
    st = os.statvfs(os.environ["NIX_BUILD_TOP"])
    build_fs = st.f_blocks * st.f_frsize
    check(swap > 0, "no swap")
    check(build_fs > mem, f"build dir filesystem holds {build_fs} bytes, MemTotal is {mem}")


def sysctl():
    wrong = []
    for key, want in SYSCTLS.items():
        with open(f"/proc/sys/{key}") as f:
            got = int(f.read())
        if got != want:
            wrong.append(f"{key}={got} (want {want})")
    check(not wrong, ", ".join(wrong))


def tmp_on_scratch():
    tmp = os.stat("/tmp").st_dev
    build = os.stat(os.environ["NIX_BUILD_TOP"]).st_dev
    check(tmp == build, f"/tmp is on device {tmp}, the build dir on {build}")


def argv0():
    got = os.environ["NVB_BUILDER_ARGV0"]
    check(got == "bash", f"builder argv[0] is {got!r}")


ENV_PROBES = [
    ("identity", identity),
    ("stdin-eof", stdin_eof),
    ("hostname", hostname),
    ("nofile", nofile),
    ("build-cores", build_cores),
    ("openpty", openpty),
    ("boundary", boundary),
    ("env-roundtrip", env_roundtrip),
    ("arch", arch),
    ("pass-as-file", pass_as_file),
    ("loopback", loopback),
    ("no-uplink", no_uplink),
    ("scratch", scratch),
    ("sysctl", sysctl),
    ("tmp-on-scratch", tmp_on_scratch),
    ("argv0", argv0),
]


def on_alarm(signum, frame):
    raise ProbeTimeout(f"timed out after {PROBE_TIMEOUT_SECONDS}s")


def run(name, fn):
    signal.alarm(PROBE_TIMEOUT_SECONDS)
    try:
        fn()
        result = "PASS"
    except Exception as e:
        reason = f"{type(e).__name__}: {e}".replace("\n", " | ")
        result = f"FAIL {reason}"
    finally:
        signal.alarm(0)
    print(f"PROBE {name} {result}", flush=True)


def run_in_fresh_dir(name, fn, root):
    def probe():
        d = os.path.join(root, name)
        os.makedirs(d)
        os.chdir(d)
        fn()
    run(name, probe)


def main():
    signal.signal(signal.SIGALRM, on_alarm)
    only = set(os.environ.get("NVB_PROBE_ONLY", "").split())
    build_top = os.environ["NIX_BUILD_TOP"]
    roots = {"build": os.path.join(build_top, "probe"),
             "out": os.path.join(os.environ["out"], ".probe")}

    for name, fn in ENV_PROBES:
        if not only or name in only:
            os.chdir(build_top)
            run(name, fn)

    for where, root in roots.items():
        for name, fn, under_out in FS_PROBES:
            full = f"{name}@{where}"
            if (not only or full in only) and (where == "build" or under_out):
                run_in_fresh_dir(full, fn, root)
        os.chdir(build_top)
        if os.path.exists(root):
            # Sockets and fifos cannot be serialised into a store path.
            try:
                shutil.rmtree(root)
            except OSError as e:
                print(f"probe: cannot remove {root}: {e}", file=sys.stderr, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
