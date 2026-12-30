#!/usr/bin/env python3
"""Write a validated encrypted recovery object using path-style S3 endpoints."""

import hashlib
import json
import os
import re
import subprocess
import tempfile
import uuid
from urllib.parse import urlsplit


def run(args, data):
    # Neither the source credentials nor the destination key belong in child env.
    result = subprocess.run(
        args,
        input=data,
        capture_output=True,
        env={"PATH": os.environ["PATH"]},
        timeout=180,
        check=False,
    )
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed with exit code {result.returncode}")
    return result.stdout


def s3(prefix, key, payload=None):
    """Send credentials to curl over stdin. Only ciphertext may be staged."""
    endpoint = os.environ[prefix + "_ENDPOINT"].rstrip("/")
    url = urlsplit(endpoint)
    if (
        url.scheme != "https"
        or not url.hostname
        or url.netloc != url.hostname
        or url.path
        or url.query
        or url.fragment
    ):
        raise ValueError("Expected an HTTPS S3 endpoint with a bare hostname")
    region = os.environ[prefix + "_REGION"]
    bucket = os.environ[prefix + "_BUCKET"]
    if not re.fullmatch(r"[a-z0-9.-]+", bucket) or not re.fullmatch(
        r"[a-z0-9-]+", region
    ):
        raise ValueError("Invalid bucket or region")
    if not re.fullmatch(r"[a-zA-Z0-9._/-]+", key) or any(
        s in ("", ".", "..") for s in key.split("/")
    ):
        raise ValueError("Invalid S3 object path")
    access = os.environ[prefix + "_ACCESS_KEY_ID"]
    secret = os.environ[prefix + "_SECRET_ACCESS_KEY"]
    if not all(re.fullmatch(r"[a-zA-Z0-9/+_=-]+", v) for v in (access, secret)):
        raise ValueError("Invalid S3 credential format")
    auth = f'user = "{access}:{secret}"\n'.encode()
    args = [
        "curl",
        "-q",
        "--config",
        "-",
        "--proto",
        "=https",
        "--silent",
        "--fail",
        "--connect-timeout",
        "10",
        "--max-time",
        "150",
        "--aws-sigv4",
        f"aws:amz:{region}:s3",
        "--write-out",
        "%{http_code}",
        "--header",
        "x-amz-content-sha256: " + hashlib.sha256(payload or b"").hexdigest(),
        f"{endpoint}/{bucket}/{key}",
    ]
    if payload is None:
        result = run(args, auth)
    else:
        with tempfile.NamedTemporaryFile() as encrypted:
            encrypted.write(payload)
            encrypted.flush()
            result = run(args + ["--upload-file", encrypted.name], auth)
    if result[-3:] != b"200":
        raise RuntimeError("Unexpected S3 response")
    return result[:-3]


def save(path, raw):
    """Use a new object name on every attempt, including a retry of the same state."""
    recipient = os.environ["AGE_RECIPIENT"]
    if not re.fullmatch(r"age1[a-z0-9]+", recipient):
        raise ValueError("Expected an age public recipient")
    encrypted = run(["age", "-r", recipient], raw)
    if not encrypted.startswith(b"age-encryption.org/v1\n") or len(encrypted) <= len(
        raw
    ):
        raise ValueError("Invalid encrypted output")
    digest = hashlib.sha256(encrypted).hexdigest()
    key = f"{path}/{uuid.uuid4().hex}-{digest}.age"
    s3("DEST", key, encrypted)
    return key


def validate_state(raw):
    """Reject missing or unexpected state. Never print the state itself."""
    state = json.loads(raw)
    if state.get("version") != 4 or not isinstance(state.get("serial"), int):
        raise ValueError("Expected a version 4 state with a serial number")
    uuid.UUID(state["lineage"])
    if not any(
        r.get("mode") == "managed" and r.get("instances") for r in state["resources"]
    ):
        raise ValueError("No managed resources in state")
    return state


def snapshot():
    key = os.environ["STATE_KEY"]
    endpoint = os.environ["SOURCE_ENDPOINT"].rstrip("/")
    if hashlib.sha256(endpoint.encode()).hexdigest() != os.environ["EXPECTED_ENDPOINT_HASH"]:
        raise ValueError("Source endpoint differs from the initialized backend")
    raw = s3("SOURCE", key)
    state = validate_state(raw)
    return save(f"{key}/{state['serial']}", raw)


def missing():
    """Name the values that no backup source supplied."""
    names = ["SOURCE_ACCESS_KEY_ID", "SOURCE_SECRET_ACCESS_KEY", "SOURCE_ENDPOINT"]
    names += ["DEST_ACCESS_KEY_ID", "DEST_SECRET_ACCESS_KEY", "DEST_BUCKET"]
    return [n for n in names + ["AGE_RECIPIENT"] if not os.environ.get(n)]


if __name__ == "__main__":
    if missing():
        raise SystemExit(
            "::error::No value for "
            + ", ".join(missing())
            + ". Supply it through backup_environment, the backup runner or backup_op_secrets."
        )
    print("Encrypted backup:", snapshot())
