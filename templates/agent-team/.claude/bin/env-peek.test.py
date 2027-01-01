"""Unit tests for env-peek.py cryptographic IV key masking."""
from __future__ import annotations

import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PEEK = Path(__file__).with_name("env-peek.py")


def fp(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()[:8]


class EnvPeekIvMaskingTest(unittest.TestCase):
    def run_peek(self, entries: list[tuple[str, str]], keys: list[str] | None = None) -> dict[str, str]:
        with tempfile.TemporaryDirectory() as tmpdir:
            env_path = Path(tmpdir) / ".env"
            env_path.write_text(
                "".join(f"{key}={value}\n" for key, value in entries),
                encoding="utf-8",
            )
            cmd = [sys.executable, str(PEEK), str(env_path), *(keys or [])]
            result = subprocess.run(cmd, capture_output=True, text=True, check=True)
        self.last_stdout = result.stdout
        lines = {}
        for line in result.stdout.splitlines():
            key, value = line.split(" = ", 1)
            lines[key] = value
        return lines

    def test_masks_cryptographic_iv_keys(self) -> None:
        cases = [
            ("PAYMENT_HASH_IV", "fake-payment-iv1"),
            ("CRYPTO_IV", "fake-crypto-iv02"),
            ("AES_IV", "fake-aes-iv-0003"),
            ("HASH_IV", "fake-hash-iv-004"),
            ("CIPHER_IV_HEX", "0011223344556677"),
            ("IV", "fake-bare-iv-005"),
            ("IV_HEX", "8899aabbccddeeff"),
            ("aes_iv", "fake-lower-iv-06"),
            ("APP.IV", "fake-dot-iv-0007"),
        ]
        got = self.run_peek(cases)
        for key, value in cases:
            with self.subTest(key=key):
                self.assertEqual(got[key], f"<set, {len(value)} chars, fp {fp(value)}>")
                self.assertNotIn(value, self.last_stdout)

    def test_masks_cryptographic_iv_variants(self) -> None:
        cases = [
            ("IV1", "fake-iv-num-0001"),
            ("AES_IV2", "fake-aes-iv-0002"),
            ("HASHIV", "fake-hashiv-0003"),
            ("aesIv", "fake-camel-00004"),
            ("ivHex", "0123456789abcdef"),
            ("HASHIV2", "fake-hashiv-0005"),
            ("aesIV", "fake-camel-00006"),
            ("aesIvHex", "fedcba9876543210"),
            ("IVHex", "0011223344556677"),
            ("PAYMENT_HASHIV", "fake-pay-iv-0007"),
            ("CIPHERIV", "fake-cipher-0008"),
            ("AES256IV", "fake-aes256-0009"),
            ("iv1", "fake-lower-iv010"),
        ]
        got = self.run_peek(cases)
        for key, value in cases:
            with self.subTest(key=key):
                self.assertEqual(got[key], f"<set, {len(value)} chars, fp {fp(value)}>")
                self.assertNotIn(value, self.last_stdout)

    def test_leaves_non_secret_iv_substrings_unmasked(self) -> None:
        cases = [
            ("LIVE_MODE", "true"),
            ("ARCHIVE_DIR", "archives"),
            ("DRIVER_NAME", "pg"),
            ("ACTIVE_ENV", "staging"),
            ("DELIVERY_URL", "standard"),
            ("IVORY_COLOR", "warm"),
            ("liveMode", "true"),
            ("archiveDir", "archives"),
            ("ivoryColor", "warm"),
            ("IvoryColor", "warm"),
            ("myIvory", "warm"),
            ("myIVORY", "warm"),
            ("DIV1", "header"),
        ]
        got = self.run_peek(cases)
        for key, value in cases:
            with self.subTest(key=key):
                self.assertEqual(got[key], value)

    def test_empty_and_missing_iv_keys(self) -> None:
        got = self.run_peek([("HASH_IV", "")], keys=["HASH_IV", "MISSING_IV"])
        self.assertEqual(got["HASH_IV"], "<empty>")
        self.assertEqual(got["MISSING_IV"], "<missing>")


if __name__ == "__main__":
    unittest.main()
