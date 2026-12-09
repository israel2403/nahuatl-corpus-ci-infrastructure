import base64
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

import nsecret


PASSPHRASE = "synthetic-test-passphrase"
VALUE = "test-only-token-1649"


class NSecretTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.store = self.root / "store"
        environment = patch.dict(os.environ, NSECRET_HOME=str(self.store))
        environment.start()
        self.addCleanup(environment.stop)
        self.assertEqual(self.call("init", prompts=[PASSPHRASE, PASSPHRASE])[0], 0)

    def call(self, *args, prompts=(), stdin=None):
        output, errors = io.StringIO(), io.StringIO()
        with (
            redirect_stdout(output),
            redirect_stderr(errors),
            patch("getpass.getpass", side_effect=prompts) as prompt,
            patch("sys.stdin", io.TextIOWrapper(io.BytesIO(stdin or b""))),
        ):
            status = nsecret.main(args)
        return status, output.getvalue(), errors.getvalue(), prompt.call_count

    def add_value(self, name="TOKEN", value=VALUE):
        self.assertEqual(self.call("add", name, prompts=[value, value]), (0, "", "", 2))

    def install_kubectl(self):
        script = self.root / "kubectl"
        script.write_text(
            """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

root = Path(os.environ["FAKE_KUBECTL_HOME"])
argv = sys.argv[1:]
with (root / "argv").open("a") as record:
    record.write(json.dumps(argv) + "\\n")
payload = sys.stdin.buffer.read()
with (root / "stdin").open("ab") as record:
    if payload:
        record.write(payload + b"\\n")

state = root / "k8s-state"
command = argv[2]
if command == "get":
    if state.exists():
        print("secret/demo")
elif command == "create" and not state.exists():
    state.write_text(json.dumps(json.loads(payload)["data"]))
elif command == "patch" and state.exists():
    current = json.loads(state.read_text())
    current.update(json.loads(payload)["data"])
    state.write_text(json.dumps(current))
else:
    sys.exit(1)
"""
        )
        script.chmod(0o700)
        environment = patch.dict(
            os.environ,
            PATH=f"{self.root}:{os.environ['PATH']}",
            FAKE_KUBECTL_HOME=str(self.root),
        )
        environment.start()
        self.addCleanup(environment.stop)
        return script

    def install_gh(self):
        script = self.root / "gh"
        script.write_text(
            """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

root = Path(__file__).parent
value = sys.stdin.buffer.read()
(root / "gh-argv").write_text(json.dumps(sys.argv[1:]))
(root / "gh-stdin").write_bytes(value)
if os.environ.get("FAKE_GH_FAILURE"):
    sys.stdout.buffer.write(value)
    sys.stderr.buffer.write(value)
    sys.exit(1)
"""
        )
        script.chmod(0o700)
        environment = patch.dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}")
        environment.start()
        self.addCleanup(environment.stop)
        return script

    def test_round_trip_and_list(self):
        self.add_value()
        self.assertEqual(self.call("verify", "TOKEN", prompts=[PASSPHRASE]), (0, f"ok {len(VALUE)}\n", "", 1))
        rc, output, errors, count = self.call("list")
        self.assertEqual((rc, errors, count), (0, "", 0))
        self.assertRegex(output, r"^TOKEN\t\d{4}-\d{2}-\d{2}T")
        self.assertIn(b"ENCRYPTED PRIVATE KEY", (self.store / "private.pem").read_bytes())
        self.assertNotIn(VALUE.encode(), (self.store / "TOKEN.json").read_bytes())
        self.assertEqual(stat.S_IMODE(self.store.stat().st_mode), 0o700)
        for item in self.store.iterdir():
            self.assertEqual(stat.S_IMODE(item.stat().st_mode), 0o600)

    def test_p384_keys_and_uncompressed_ephemeral_point(self):
        self.add_value()
        public = serialization.load_pem_public_key((self.store / "public.pem").read_bytes())
        private = serialization.load_pem_private_key(
            (self.store / "private.pem").read_bytes(), PASSPHRASE.encode()
        )
        self.assertIsInstance(public, ec.EllipticCurvePublicKey)
        self.assertIsInstance(private, ec.EllipticCurvePrivateKey)
        self.assertEqual(public.curve.name, "secp384r1")
        self.assertEqual(private.curve.name, "secp384r1")
        envelope = json.loads((self.store / "TOKEN.json").read_text())
        point = base64.b64decode(envelope["ephemeral"], validate=True)
        self.assertEqual((len(point), point[0]), (97, 4))
        ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP384R1(), point)

    def test_rejects_other_elliptic_curves(self):
        self.add_value()
        key = ec.generate_private_key(ec.SECP256R1())
        (self.store / "private.pem").write_bytes(key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.BestAvailableEncryption(PASSPHRASE.encode()),
        ))
        self.assertEqual(
            self.call("verify", "TOKEN", prompts=[PASSPHRASE]),
            (2, "", "decryption failed\n", 1),
        )
        (self.store / "public.pem").write_bytes(key.public_key().public_bytes(
            serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
        ))
        self.assertEqual(self.call("generate", "OTHER"), (1, "", "invalid public key\n", 0))

    def test_init_and_add_refuse_to_overwrite(self):
        self.add_value()
        self.assertEqual(self.call("init")[0], 1)
        self.assertEqual(self.call("add", "TOKEN", "--stdin", stdin=b"replacement")[0], 1)
        self.assertEqual(self.call("add", "TOKEN", "--force", "--stdin", stdin=b"replacement")[0], 0)
        self.assertEqual(self.call("verify", "TOKEN", prompts=[PASSPHRASE])[1], "ok 11\n")
        self.assertEqual(self.call("remove", "TOKEN"), (0, "", "", 0))
        self.assertFalse((self.store / "TOKEN.json").exists())

    def test_wrong_passphrase_is_generic(self):
        self.add_value()
        self.assertEqual(self.call("verify", "TOKEN", prompts=["synthetic-wrong"]), (2, "", "decryption failed\n", 1))

    def test_aad_prevents_renaming(self):
        self.add_value()
        (self.store / "TOKEN.json").rename(self.store / "RENAMED.json")
        self.assertEqual(self.call("verify", "RENAMED", prompts=[PASSPHRASE]), (2, "", "decryption failed\n", 1))

    def test_inject_env_preserves_lines_and_tightens_mode(self):
        self.add_value()
        destination = self.root / "stack.env"
        destination.write_bytes(
            b"# comment\r\nOTHER='keep\r\nTOKEN=inside-quote\r\n'\r\n"
            b"TOKEN=\"old # value\" # inline comment\r\n"
        )
        destination.chmod(0o644)
        self.assertEqual(
            self.call("inject", "TOKEN", "--env-file", str(destination), "--var", "TOKEN", prompts=[PASSPHRASE]),
            (0, "", "", 1),
        )
        self.assertEqual(
            destination.read_bytes(),
            f"# comment\r\nOTHER='keep\r\nTOKEN=inside-quote\r\n'\r\nTOKEN={VALUE} # inline comment\r\n".encode(),
        )
        self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o600)

    def test_inject_env_rejects_newlines_and_store_destination(self):
        self.assertEqual(self.call("add", "TOKEN", "--stdin", stdin=b"one\ntwo\n")[0], 0)
        destination = self.root / "stack.env"
        rc, output, errors, count = self.call(
            "inject", "TOKEN", "--env-file", str(destination), "--var", "TOKEN", prompts=[PASSPHRASE],
        )
        self.assertEqual((rc, output, count), (1, "", 1))
        self.assertIn("cannot contain newlines", errors)
        self.assertFalse(destination.exists())
        self.assertEqual(
            self.call("inject", "TOKEN", "--env-file", str(self.store / "private.pem"), "--var", "TOKEN", prompts=[PASSPHRASE])[0],
            1,
        )

    def test_refuses_loose_store_and_file_permissions(self):
        self.store.chmod(0o755)
        self.assertEqual(self.call("generate", "TOKEN")[0], 1)
        self.store.chmod(0o700)
        (self.store / "public.pem").chmod(0o644)
        self.assertEqual(self.call("generate", "TOKEN")[0], 1)

    def test_kubernetes_create_and_patch_keep_value_off_argv(self):
        self.install_kubectl()
        self.add_value()
        first = self.call(
            "inject", "TOKEN", "--k8s-secret", "staging/demo", "--key", "first", prompts=[PASSPHRASE],
        )
        second = self.call(
            "inject", "TOKEN", "--k8s-secret", "staging/demo", "--key", "second", prompts=[PASSPHRASE],
        )
        self.assertEqual(first, (0, "", "", 1))
        self.assertEqual(second, (0, "", "", 1))
        value_b64 = base64.b64encode(VALUE.encode()).decode()
        argv_text = (self.root / "argv").read_text()
        self.assertNotIn(VALUE, argv_text)
        self.assertNotIn(value_b64, argv_text)
        commands = [json.loads(line)[2] for line in argv_text.splitlines()]
        self.assertEqual(commands, ["get", "create", "get", "patch"])
        self.assertIn(value_b64, (self.root / "stdin").read_text())
        self.assertEqual(json.loads((self.root / "k8s-state").read_text()), {"first": value_b64, "second": value_b64})

    def test_github_value_uses_stdin_only(self):
        self.install_gh()
        self.add_value()
        result = self.call(
            "inject", "TOKEN", "--github-secret", "my-org/demo.repo:CI_TOKEN",
            "--github-env", "staging-v1.0", prompts=[PASSPHRASE],
        )
        self.assertEqual(result, (0, "", "", 1))
        argv = json.loads((self.root / "gh-argv").read_text())
        self.assertEqual(argv, [
            "secret", "set", "CI_TOKEN", "--repo", "my-org/demo.repo", "--env", "staging-v1.0",
        ])
        self.assertFalse(any(VALUE in argument for argument in argv))
        self.assertEqual((self.root / "gh-stdin").read_bytes(), VALUE.encode())

    def test_github_failure_suppresses_child_output(self):
        self.install_gh()
        self.add_value()
        with patch.dict(os.environ, FAKE_GH_FAILURE="1"):
            result = self.call(
                "inject", "TOKEN", "--github-secret", "owner/repo:CI_TOKEN", prompts=[PASSPHRASE],
            )
        self.assertEqual(result, (1, "", "GitHub Actions secret injection failed\n", 1))

    def test_invalid_github_targets_fail_before_prompting(self):
        for resource, extra in (
            ("owner/repo", []),
            ("-owner/repo:CI_TOKEN", []),
            ("owner/extra/repo:CI_TOKEN", []),
            ("owner/repo:9TOKEN", []),
            ("owner/repo:github_TOKEN", []),
            ("owner/repo:CI_TOKEN", ["--github-env", "bad env"]),
        ):
            with self.subTest(resource=resource, extra=extra):
                result = self.call("inject", "TOKEN", "--github-secret", resource, *extra)
                self.assertEqual((result[0], result[3]), (1, 0))

    def test_generate_and_add_stdin_do_not_prompt(self):
        self.assertEqual(self.call("generate", "RANDOM", "--length", "17", "--alphabet", "urlsafe"), (0, "RANDOM\n", "", 0))
        self.assertEqual(self.call("verify", "RANDOM", prompts=[PASSPHRASE])[1], "ok 17\n")
        self.assertEqual(self.call("add", "TOKEN", "--stdin", stdin=b"one\n\n"), (0, "", "", 0))
        self.assertEqual(self.call("verify", "TOKEN", prompts=[PASSPHRASE])[1], "ok 4\n")

    def test_batch_prompts_once_for_mixed_targets(self):
        kubectl = self.install_kubectl()
        gh = self.install_gh()
        self.add_value()
        self.add_value("OTHER", "other-test-value")
        destination = self.root / "stack.env"
        plan = self.root / "plan.json"
        plan.write_text(json.dumps([
            {"name": "TOKEN", "env_file": str(destination), "var": "TOKEN"},
            {"name": "OTHER", "k8s_secret": "staging/demo", "key": "other", "kubectl": str(kubectl)},
            {"name": "TOKEN", "github_secret": "owner/repo:CI_TOKEN", "gh": str(gh)},
        ]))
        self.assertEqual(self.call("inject-batch", str(plan), prompts=[PASSPHRASE]), (0, "", "", 1))
        self.assertEqual(destination.read_text(), f"TOKEN={VALUE}\n")
        self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o600)
        state = json.loads((self.root / "k8s-state").read_text())
        self.assertEqual(base64.b64decode(state["other"]), b"other-test-value")
        self.assertEqual(
            json.loads((self.root / "gh-argv").read_text()),
            ["secret", "set", "CI_TOKEN", "--repo", "owner/repo"],
        )
        self.assertEqual((self.root / "gh-stdin").read_bytes(), VALUE.encode())

    def test_argv_errors_do_not_echo_unrecognized_values(self):
        result = self.call("add", "TOKEN", VALUE)
        self.assertEqual(result[0], 1)
        self.assertNotIn(VALUE, result[1] + result[2])

    def test_no_tty_never_reads_echoed_input(self):
        result = subprocess.run(
            [sys.executable, nsecret.__file__, "verify", "TOKEN"],
            input=PASSPHRASE,
            capture_output=True,
            text=True,
            start_new_session=True,
            check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr, "a terminal with hidden input is required\n")
        self.assertNotIn(PASSPHRASE, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
