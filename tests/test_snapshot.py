"""Check S3 snapshot boundaries without reading credentials or calling the network."""

import hashlib
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import snapshot  # noqa: E402

STATE = json.dumps(
    {
        "version": 4,
        "serial": 3,
        "lineage": "01234567-89ab-cdef-0123-456789abcdef",
        "resources": [{"mode": "managed", "instances": [{}]}],
    }
).encode()


class Snapshot(unittest.TestCase):
    def test_empty_or_malformed(self):
        for bad in [b"{}", b"not JSON", STATE.replace(b"managed", b"data")]:
            with self.assertRaises(ValueError):
                snapshot.validate_state(bad)

    @patch.dict(
        os.environ,
        {
            "STATE_KEY": "fixture/terraform.tfstate",
            "AGE_RECIPIENT": "age1fixture",
            "SOURCE_ENDPOINT": "https://fixture/",
            "EXPECTED_ENDPOINT_HASH": hashlib.sha256(b"https://fixture").hexdigest(),
        },
    )
    @patch.object(snapshot, "s3")
    @patch.object(snapshot, "run")
    def test_only_ciphertext_crosses_the_boundary(self, run, s3):
        with patch.dict(os.environ, {"SOURCE_ENDPOINT": "https://other"}):
            with self.assertRaisesRegex(ValueError, "endpoint"):
                snapshot.snapshot()
            s3.assert_not_called()
        s3.return_value = STATE
        run.return_value = STATE
        with self.assertRaises(ValueError):
            snapshot.snapshot()
        s3.assert_called_once_with("SOURCE", os.environ["STATE_KEY"])
        encrypted = b"age-encryption.org/v1\n" + b"x" * 250
        run.return_value = encrypted
        first = snapshot.snapshot()
        second = snapshot.snapshot()
        self.assertNotEqual(first, second)
        self.assertTrue(first.startswith("fixture/terraform.tfstate/3/"))
        s3.assert_called_with("DEST", second, encrypted)
        run.assert_called_with(["age", "-r", "age1fixture"], STATE)

    @patch.dict(
        os.environ,
        {
            "SOURCE_ENDPOINT": "https://store.invalid",
            "SOURCE_BUCKET": "example",
            "SOURCE_REGION": "auto",
            "SOURCE_ACCESS_KEY_ID": "id",
            "SOURCE_SECRET_ACCESS_KEY": "privatevalue",
        },
    )
    @patch.object(snapshot, "run")
    def test_requests(self, run):
        with self.assertRaises(ValueError):
            snapshot.s3("SOURCE", "../state")
        with patch.dict(os.environ, {"SOURCE_ENDPOINT": "http://insecure.invalid"}):
            with self.assertRaises(ValueError):
                snapshot.s3("SOURCE", "state")
        run.assert_not_called()
        run.return_value = b"untrusted302"
        with self.assertRaises(RuntimeError):
            snapshot.s3("SOURCE", "state")
        run.return_value = STATE + b"200"
        self.assertEqual(snapshot.s3("SOURCE", "state"), STATE)
        command, stdin = run.call_args.args
        self.assertNotIn("privatevalue", str(command))
        self.assertIn(b"privatevalue", stdin)

    def test_missing_values_are_named(self):
        script = Path(snapshot.__file__)
        result = subprocess.run(
            [sys.executable, "-I", script],
            env={"PATH": os.environ["PATH"], "SOURCE_ENDPOINT": "privatevalue", "DEST_BUCKET": ""},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertTrue(result.stderr.startswith("::error::No value for SOURCE_ACCESS_KEY_ID, "))
        self.assertIn("DEST_BUCKET, AGE_RECIPIENT.", result.stderr)
        self.assertNotIn("SOURCE_ENDPOINT", result.stderr)
        self.assertNotIn("privatevalue", result.stderr)
