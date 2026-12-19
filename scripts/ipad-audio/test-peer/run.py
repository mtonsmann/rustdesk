"""Run real RustDesk peers only in the disposable Apple Silicon build job."""

import contextlib
import hashlib
import json
import os
import pathlib
import platform
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time


Path = pathlib.Path
LEGACY = "https://github.com/rustdesk/rustdesk/releases/download/1.4.6/rustdesk-1.4.6-aarch64.dmg"
DIGEST = "0cd498e3f99c878bfa3c54996089b9671fdd15aee5d1ac160444841f95ea01bc"
TEST = "forwarded_microphone::peer_tests::authenticated_peer"
# RustDesk listens on a wildcard address. Only allow loopback traffic for these
# processes and their children, without altering the machine's firewall or TCC.
LOCAL = """(version 1)
(allow default)
(deny network-outbound (remote ip "*:*"))
(allow network-outbound (remote ip "localhost:*"))
(deny network-inbound (local ip "*:*"))
(allow network-inbound (local ip "localhost:*"))
"""


def test_binary():
    features = subprocess.check_output(
        ["./build.py", "--flutter", "--hwcodec", "--unix-file-copy-paste",
         "--screencapturekit", "--print-features"], text=True).strip()
    command = [
        "cargo", "--config", "build/ipad-audio/mac-cargo.toml", "test", "--locked",
        "--release", "--lib", "--features", features, "--no-run", "--message-format=json",
    ]
    env = dict(os.environ, MACOSX_DEPLOYMENT_TARGET="12.3", RUSTDESK_AUDIO_EXCLUDES_SELF="1")
    for line in subprocess.check_output(command, env=env, text=True).splitlines():
        item = json.loads(line)
        if item.get("executable") and item["target"]["name"] == "librustdesk":
            return Path(item["executable"])
    raise RuntimeError("No RustDesk test binary")


@contextlib.contextmanager
def official_app(root):
    image, mount = root / "official.dmg", root / "official"
    mount.mkdir()
    subprocess.run(["curl", "-fsSL", "--proto", "=https", "--retry", "3",
                    LEGACY, "-o", image], check=True)
    if hashlib.sha256(image.read_bytes()).hexdigest() != DIGEST:
        raise RuntimeError("Official disk image checksum mismatch")
    subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse",
                    "-mountpoint", mount, image], check=True)
    try:
        yield mount / "RustDesk.app/Contents/MacOS/RustDesk"
    finally:
        subprocess.run(["hdiutil", "detach", "-quiet", mount], check=True)


def home(path, name, port, password=None, allow=False):
    prefs = path / "Library/Preferences" / ("com.carriez." + name)
    prefs.mkdir(parents=True)
    config = {
        "custom-rendezvous-server": "127.0.0.1",
        "api-server": "http://127.0.0.1:1",
        "relay-server": "127.0.0.1",
        "enable-check-update": "N", "enable-lan-discovery": "N",
        "enable-clipboard": "N", "enable-file-transfer": "N",
        "enable-terminal": "N", "enable-tunnel": "N",
    }
    if password:
        (prefs / (name + ".toml")).write_text(f"password = '{password}'\n")
        config.update({
            "direct-server": "Y", "direct-access-port": str(port),
            "whitelist": "127.0.0.1", "approve-mode": "password",
            "verification-method": "use-permanent-password",
            "enable-keyboard": "Y", "enable-audio": "Y",
        })
        if allow:
            config["allow-forwarded-microphone"] = "Y"
    else:
        config["stop-service"] = "Y"
    (prefs / (name + "2.toml")).write_text(
        "[options]\n" + "".join(f"{k} = '{v}'\n" for k, v in config.items()))
    return prefs


@contextlib.contextmanager
def launch(path, command, **extra):
    env = {k: os.environ[k] for k in (
        "GITHUB_ACTIONS", "RUNNER_ENVIRONMENT", "RUNNER_OS", "RUNNER_TEMP",
        "USER", "PATH", "TMPDIR", "LANG") if k in os.environ}
    env.update(HOME=str(path), CFFIXED_USER_HOME=str(path), RUST_LOG="off", **extra)
    proc = subprocess.Popen(
        ["/usr/bin/sandbox-exec", "-p", LOCAL, *command], env=env, cwd=path,
        start_new_session=True, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE if extra else subprocess.DEVNULL, stderr=subprocess.STDOUT)
    try:
        yield proc
    finally:
        def signal_group(sig):
            # The --connect helper normally exits before the GUI logs in.
            # macOS can report EPERM for an exited, unreaped child.
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, sig)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    if proc.poll() is None:
                        raise

        signal_group(signal.SIGTERM)
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            signal_group(signal.SIGKILL)
            proc.wait()


def wait_for(proc, predicate, reason):
    for _ in range(150):
        if proc.poll() is not None:
            raise RuntimeError(f"App exited ({proc.returncode}) before {reason}")
        if predicate():
            return
        time.sleep(0.2)
    raise RuntimeError("Timed out waiting for " + reason)


def legacy_client(path, app, port, password):
    prefs = home(path, app.name, port)
    # On macOS the second invocation delivers the CLI request to the main window.
    with launch(path, [app, "--no-server"]) as gui:
        def url_listener():
            # The prior server may have left a socket file. Check this process.
            files = subprocess.run(
                ["lsof", "-nP", "-a", "-p", str(gui.pid), "-U", "-Fn"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            return any(line.endswith(b"/tmp/RustDesk/ipc_url")
                       for line in files.stdout.splitlines())
        wait_for(gui, url_listener, "official client's URL listener")
        with launch(path, [app, "--connect", f"127.0.0.1:{port}", "--password", password]):
            def peer_saved():
                # Only an accepted LoginResponse with PeerInfo populates info.platform.
                return any(re.search(r"""(?m)^platform\s*=\s*['"]Mac\s?OS['"]""",
                                     peer.read_text(), re.I)
                           for peer in (prefs / "peers").glob("*.toml"))
            wait_for(gui, peer_saved, "official client's authenticated Mac peer")


def progress(output):
    # Only surface literal test milestones and assertion line numbers.
    markers = re.findall(rb"PEER_TEST=(connected|login|accepted|capable|ready|stop)\b", output)
    line = re.search(rb"client\.rs:(\d+):", output)
    stage = " after " + markers[-1].decode() if markers else ""
    return stage + (" at client.rs:" + line[1].decode() if line else "")


def run_case(path, mode, official, fork, binary):
    host = official if mode == "legacy" else fork
    password = "P" + secrets.token_hex(12)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    server, client = path / "host", path / "client"
    home(server, host.name, port, password, mode == "allow")
    with launch(server, [host, "--server"]) as proc:
        def listening():
            return subprocess.run(
                ["lsof", "-nP", "-a", "-p", str(proc.pid), f"-iTCP:{port}", "-sTCP:LISTEN"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        wait_for(proc, listening, "host's direct listener")
        if mode == "reverse":
            legacy_client(client, official, port, password)
            return
        home(client, fork.name, port)
        with launch(client, [binary, "--ignored", "--exact", TEST, "--nocapture"],
                    RUSTDESK_PEER_PORT=str(port), RUSTDESK_PEER_TEST=mode) as peer:
            try:
                output, _ = peer.communicate((password + "\n").encode(), timeout=45)
            except subprocess.TimeoutExpired as error:
                raise RuntimeError("Peer test timed out" + progress(error.output or b"")) from None
            if peer.returncode or b"1 passed" not in output:
                # Never publish app logs, IDs, login material, or peer messages.
                raise RuntimeError(f"Peer test failed ({peer.returncode})" + progress(output))


def main():
    if (os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"
            or os.getenv("RUNNER_OS") != "macOS" or platform.machine() != "arm64"
            or platform.system() != "Darwin" or os.geteuid() == 0):
        sys.exit("Only run on a disposable GitHub-hosted Apple Silicon runner")
    os.umask(0o077)
    os.chdir(Path(__file__).resolve().parents[3])
    fork = Path(os.getenv("RUSTDESK_PEER_APP", "flutter/build/macos/Build/Products/Release/"
                          "RustDeskAudio.app/Contents/MacOS/RustDeskAudio")).resolve(strict=True)
    binary = test_binary()
    failed = []
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as temp:
        with official_app(Path(temp)) as official:
            for mode in ("legacy", "reverse", "deny", "allow"):
                print(f"Running {mode} peer test", flush=True)
                try:
                    run_case(Path(temp) / mode, mode, official, fork, binary)
                    print(f"PASS {mode}", flush=True)
                except RuntimeError as error:
                    failed.append(mode)
                    print(f"FAIL {mode} — {error}", flush=True)
    if failed:
        sys.exit("Failed peer tests: " + ", ".join(failed))


if __name__ == "__main__":
    main()
