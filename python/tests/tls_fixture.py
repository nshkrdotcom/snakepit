"""Private, one-case mTLS certificates for the two checkout consumers."""
import os
from pathlib import Path
import shutil
import subprocess


def find_openssl():
    if command := shutil.which("openssl"):
        return command
    if os.name == "nt" and (git := shutil.which("git")):
        bundled = Path(git).resolve().parent.parent / "usr/bin/openssl.exe"
        if bundled.is_file():
            return str(bundled)


def issue_certificates(root, openssl=None):
    openssl = openssl or find_openssl()
    if not openssl:
        raise RuntimeError("TLS fixture requires OpenSSL")

    def run(*args):
        result = subprocess.run([openssl, *args], cwd=root, check=True,
                                capture_output=True, timeout=15)
        if len(result.stdout) + len(result.stderr) >= 65_536:
            raise RuntimeError("unexpected certificate tool output")

    run("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=snakepit-private-fixture-ca", "-keyout", "ca.key", "-out", "ca.pem")
    for serial, name in enumerate(("service", "controller"), 1):
        (root / (name + ".ext")).write_text(
            "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n"
            "extendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:" + name + ".invalid\n")
        run("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" + name + ".invalid",
            "-keyout", name + ".key", "-out", name + ".csr")
        run("x509", "-req", "-in", name + ".csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-set_serial", str(serial), "-days", "1", "-extfile", name + ".ext", "-out", name + ".pem")
