import os
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "development" / "purge-voice-key.sh"
LOGIN = Path.home() / "Library/Keychains/login.keychain-db"


def run(service, keychain, security_bin=None):
    env = dict(os.environ)
    if security_bin:
        env["SECURITY_BIN"] = str(security_bin)
    return subprocess.run(["bash", str(SCRIPT), service, str(keychain)], env=env, capture_output=True, text=True)


class PurgeVoiceKeyTests(unittest.TestCase):
    def fake(self, body):
        d = tempfile.mkdtemp()
        p = Path(d) / "security"
        p.write_text("#!/bin/bash\n" + body)
        p.chmod(0o755)
        kc = Path(d) / "kc.keychain-db"
        kc.write_text("")
        return p, kc

    def test_exit_44_with_another_message_is_not_confirmation(self):
        p, kc = self.fake('echo "security: some other failure" >&2; exit 44\n')
        r = run("svc", kc, p)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not confirmed", r.stderr)
        self.assertIn("by hand", r.stderr)

    def test_missing_keychain_file_fails(self):
        r = run("svc", "/nonexistent/kc.keychain-db")
        self.assertEqual(r.returncode, 1)
        self.assertIn("not confirmed", r.stderr)

    def test_not_found_message_means_absent(self):
        p, kc = self.fake('echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2; exit 44\n')
        r = run("svc", kc, p)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_record_that_survives_delete_fails(self):
        p, kc = self.fake('[[ $1 == find-generic-password ]] && exit 0\nexit 0\n')
        r = run("svc", kc, p)
        self.assertEqual(r.returncode, 1)
        self.assertIn("still there", r.stderr)

    @unittest.skipUnless(os.environ.get("DICT_LIVE_KEYCHAIN_TEST") == "1", "set DICT_LIVE_KEYCHAIN_TEST=1")
    def test_live_removes_a_test_record_only(self):
        svc = f"Dict Local AI voice key purge test {uuid.uuid4()}"
        other = svc + " other"
        try:
            for service in (svc, other):
                subprocess.run(
                    ["/usr/bin/security", "add-generic-password", "-s", service, "-a", "voice-key-1", "-w", "x", str(LOGIN)],
                    check=True,
                )
            r = run(svc, LOGIN)
            self.assertEqual(r.returncode, 0, r.stderr)
            gone = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", svc, "-a", "voice-key-1", str(LOGIN)], capture_output=True)
            self.assertEqual(gone.returncode, 44)
            kept = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", other, "-a", "voice-key-1", str(LOGIN)], capture_output=True)
            self.assertEqual(kept.returncode, 0)
        finally:
            subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", other, "-a", "voice-key-1", str(LOGIN)], capture_output=True)
            subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", svc, "-a", "voice-key-1", str(LOGIN)], capture_output=True)


if __name__ == "__main__":
    unittest.main()
