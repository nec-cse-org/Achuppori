"""Verify signed Android builds before replacing either download."""
import ctypes
import filecmp
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
NAMES = ("achuppori.apk", "achuppori-x86_64.apk")
ARM = {"armeabi-v7a", "arm64-v8a"}
INTEL = {"x86_64"}


def inspect_apk(path, expected_abis=None):
    path = Path(path).absolute()
    if (path.suffix.lower() != ".apk" or not path.is_file() or path.is_symlink()
            or not 0 < path.stat().st_size <= 25_000_000 or not zipfile.is_zipfile(path)):
        raise ValueError(f"Invalid APK: {path.name}")
    target = json.loads((ROOT / "deploy/android/assetlinks.json").read_bytes())[0]["target"]

    def run(tool, *args):
        exe = shutil.which(tool)
        if not exe:
            raise ValueError(f"Install Android build tools and put {tool} on PATH")
        return subprocess.check_output([exe, *args, str(path)], text=True, errors="replace", timeout=60)

    certs = run("apksigner", "verify", "--print-certs")
    signers = re.findall(r"^Signer #\d+ certificate SHA-256 digest: ([a-fA-F0-9]{64})\s*$", certs, re.M)
    trusted = {s.replace(":", "").lower() for s in target["sha256_cert_fingerprints"]}
    if len(signers) != 1 or signers[0].lower() not in trusted:
        raise ValueError("Unexpected APK signing certificate")
    info = run("aapt", "dump", "badging")
    package = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", info, re.M)
    native = re.search(r"^native-code: (.+)$", info, re.M)
    abis = set(re.findall(r"'([^']+)'", native[1])) if native else set()
    if not package or package[1] != target["package_name"] or "application-debuggable" in info:
        raise ValueError("Unexpected Android package or debug build")
    if abis not in (ARM, INTEL) or (expected_abis and abis != expected_abis):
        raise ValueError("Incorrect APK architecture")
    return int(package[2]), package[3], signers[0].lower()


def verify_pair(arm, intel):
    version = inspect_apk(arm, ARM)
    if inspect_apk(intel, INTEL) != version:
        raise ValueError("APK versions or signing certificates differ")
    return version


def exchange(left, right):
    # Both public files switch at once on Linux, with the previous pair kept for rollback.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renameat2(-100, os.fsencode(left), -100, os.fsencode(right), 2):
        raise OSError(ctypes.get_errno(), "Cannot exchange download directories")


def publish(arm, intel, backend, public, verify):
    if backend.resolve() == public.resolve() or any(d.is_symlink() or not d.is_dir() for d in (backend, public)):
        raise ValueError("Unexpected download directory")
    if any(p.name not in NAMES or p.is_symlink() or not p.is_file() for p in public.iterdir()):
        raise ValueError("Unexpected content in public downloads")
    with (tempfile.TemporaryDirectory(dir=public.parent) as staging,
          tempfile.TemporaryDirectory(dir=backend.parent) as private):
        pair = Path(staging) / "downloads"
        pair.mkdir(mode=0o755)
        for src, name in zip((arm, intel), NAMES):
            if not Path(src).is_file() or Path(src).stat().st_size > 25_000_000:
                raise ValueError("Missing or oversized APK")
            shutil.copyfile(src, pair / name)
            (pair / name).chmod(0o644)
        version = verify_pair(*(pair / n for n in NAMES))
        # Docker bind-mounts the backend directory, so keep its inode stable.
        saved = Path(private)
        for name in NAMES:
            dest = backend / name
            if dest.is_symlink():
                raise ValueError("Unexpected APK symlink")
            if dest.exists():
                shutil.copy2(dest, saved / name)
            shutil.copy2(pair / name, saved / (name + ".new"))
        switched = False
        try:
            for name in NAMES:
                (saved / (name + ".new")).replace(backend / name)
            exchange(pair, public)
            switched = True
            for name in NAMES:
                if not filecmp.cmp(backend / name, public / name, shallow=False):
                    raise ValueError("Published files differ")
            verify()
        except BaseException:
            if switched:
                exchange(pair, public)
            for name in NAMES:
                if (saved / name).exists():
                    (saved / name).replace(backend / name)
                else:
                    (backend / name).unlink(missing_ok=True)
            raise
        return version
