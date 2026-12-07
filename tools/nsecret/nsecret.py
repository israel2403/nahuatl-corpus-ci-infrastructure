#!/usr/bin/env python3
"""Store encrypted secrets and inject them without displaying their values."""

import argparse
import base64
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import getpass
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import warnings

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


NAME = re.compile(r"[A-Za-z0-9_.-]{1,64}")
ENV_VAR = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
ENV_ASSIGNMENT = re.compile(rb"^[ \t]*(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)[ \t]*=")
ENV_COMMENT = re.compile(rb"[ \t]+#[^\r\n]*")
ENV_QUOTED = {
    b'"': re.compile(rb'[^"\\]*(?:\\.[^"\\]*)*"'),
    b"'": re.compile(rb"[^'\\]*(?:\\.[^'\\]*)*'"),
}
DNS_LABEL = re.compile(r"[a-z0-9](?:[-a-z0-9]{0,61}[a-z0-9])?")
K8S_KEY = re.compile(r"[A-Za-z0-9_.-]{1,253}")
GITHUB_OWNER = re.compile(r"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*")
GITHUB_REPO = re.compile(r"[A-Za-z0-9_.-]{1,100}")
GITHUB_ENV = re.compile(r"[A-Za-z0-9_.-]{1,255}")
PRIVATE_KEY = "private.pem"
PUBLIC_KEY = "public.pem"
CURVE = ec.SECP384R1()


class UserError(Exception):
    pass


class DecryptionError(Exception):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse can include unrecognized argument contents in errors.
        raise UserError("invalid arguments; see --help")


def prompt(label):
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            return getpass.getpass(label)
    except (getpass.GetPassWarning, EOFError, OSError):
        raise UserError("a terminal with hidden input is required") from None


def confirmed(label):
    value = prompt(label)
    if value != prompt("Confirm: "):
        raise UserError("entries do not match")
    return value


def secret_name(name):
    if not isinstance(name, str) or not NAME.fullmatch(name):
        raise UserError("invalid secret name")
    return name


def store_path():
    configured = os.environ.get("NSECRET_HOME")
    return Path(configured).expanduser() if configured else Path.home() / ".local/share/nsecret"


@contextmanager
def locked_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield fd
    finally:
        os.close(fd)


@contextmanager
def open_store(create=False):
    path = store_path()
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not path.exists() and not path.is_symlink():
        raise UserError("store is missing; run nsecret init")
    with locked_directory(path) as fd:
        info = os.fstat(fd)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & ~0o700:
            raise UserError("store directory must be owned by you and mode 0700 or stricter")
        for entry in path.iterdir():
            info = entry.lstat()
            if (
                not stat.S_ISREG(info.st_mode)
                or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) & ~0o600
            ):
                raise UserError("store files must be owned by you and mode 0600 or stricter")
        yield path


def atomic_write(path, data, mode=0o600):
    fd, temporary = tempfile.mkstemp(prefix=".nsecret-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(data)
            output.flush()
            os.fchmod(output.fileno(), mode)
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def initialize(store):
    private_path = store / PRIVATE_KEY
    public_path = store / PUBLIC_KEY
    if private_path.exists() or public_path.exists():
        raise UserError("a key already exists")
    passphrase = confirmed("Master passphrase: ")
    if len(passphrase) < 12:
        raise UserError("master passphrase must be at least 12 characters")

    key = ec.generate_private_key(CURVE)
    private_pem = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.BestAvailableEncryption(passphrase.encode("utf-8")),
    )
    public_pem = key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    )
    atomic_write(private_path, private_pem)
    try:
        atomic_write(public_path, public_pem)
    except OSError:
        private_path.unlink()
        raise


def encoded(data):
    return base64.b64encode(data).decode("ascii")


def decoded(value):
    return base64.b64decode(value, validate=True)


def encryption_key(private, public):
    return HKDF(
        algorithm=hashes.SHA256(), length=32, salt=None, info=b"nsecret envelope v2"
    ).derive(private.exchange(ec.ECDH(), public))


def save_secret(store, name, value, force):
    path = store / f"{name}.json"
    if path.exists() and not force:
        raise UserError("secret already exists; use --force to replace it")
    public_path = store / PUBLIC_KEY
    if not public_path.exists():
        raise UserError("public key is missing; run nsecret init")
    public = serialization.load_pem_public_key(public_path.read_bytes())
    if not isinstance(public, ec.EllipticCurvePublicKey) or public.curve.name != CURVE.name:
        raise UserError("invalid public key")

    ephemeral = ec.generate_private_key(CURVE)
    nonce = secrets.token_bytes(12)
    ciphertext = AESGCM(encryption_key(ephemeral, public)).encrypt(
        nonce, value.encode("utf-8"), name.encode("ascii")
    )
    envelope = {
        "created": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "ephemeral": encoded(ephemeral.public_key().public_bytes(
            serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint
        )),
        "nonce": encoded(nonce),
        "ciphertext": encoded(ciphertext),
    }
    atomic_write(path, json.dumps(envelope).encode("ascii") + b"\n")


def unlock(store):
    path = store / PRIVATE_KEY
    if not path.exists():
        raise UserError("private key is missing; run nsecret init")
    passphrase = prompt("Master passphrase: ")
    try:
        private = serialization.load_pem_private_key(
            path.read_bytes(), password=passphrase.encode("utf-8")
        )
        if not isinstance(private, ec.EllipticCurvePrivateKey) or private.curve.name != CURVE.name:
            raise DecryptionError
        return private
    except (ValueError, TypeError):
        raise DecryptionError from None


def decrypt(store, name, private):
    path = store / f"{name}.json"
    if not path.exists():
        raise UserError("secret does not exist")
    try:
        envelope = json.loads(path.read_bytes())
        peer = ec.EllipticCurvePublicKey.from_encoded_point(CURVE, decoded(envelope["ephemeral"]))
        aes = AESGCM(encryption_key(private, peer))
        return aes.decrypt(
            decoded(envelope["nonce"]), decoded(envelope["ciphertext"]), name.encode("ascii")
        ).decode("utf-8")
    except Exception:
        # Malformed envelopes and authentication failures share one public error.
        raise DecryptionError from None


def list_secrets(store):
    for path in sorted(store.glob("*.json")):
        name = secret_name(path.name[:-5])
        stamp = datetime.fromisoformat(json.loads(path.read_bytes())["created"])
        print(name, stamp.astimezone(timezone.utc).isoformat(timespec="seconds"), sep="\t")


def env_value(value):
    if any(char in value for char in "\r\n\0"):
        raise UserError("env-file values cannot contain newlines or NUL")
    if re.fullmatch(r"[A-Za-z0-9_./:@%+=,-]*", value):
        return value.encode("utf-8")
    # Compose interpolates double-quoted values. Escape dollar signs as literals.
    return json.dumps(value.replace("$", "$$"), ensure_ascii=False).encode("utf-8")


def inject_env(path, var, value):
    path = Path(path).expanduser()
    if path.parent.resolve() == store_path().resolve():
        raise UserError("env files must be outside the encrypted store directory")
    assignment = var.encode("ascii") + b"=" + env_value(value)
    variable = var.encode("ascii")
    with locked_directory(path.parent):
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            original = b""
            mode = 0o600
        else:
            with os.fdopen(fd, "rb") as source:
                info = os.fstat(source.fileno())
                if not stat.S_ISREG(info.st_mode):
                    raise UserError("env file must be a regular file")
                original = source.read()
                mode = stat.S_IMODE(info.st_mode) & 0o600

        result = []
        replaced = False
        open_quote = None
        for line in original.splitlines(keepends=True):
            if open_quote is not None:
                if ENV_QUOTED[open_quote].match(line.rstrip(b"\r\n")):
                    open_quote = None
                result.append(line)
                continue
            match = ENV_ASSIGNMENT.match(line)
            if match is None:
                result.append(line)
                continue
            raw_value = line[match.end():].rstrip(b"\r\n")
            content = raw_value.lstrip(b" \t")
            quote = content[:1]
            if quote in ENV_QUOTED:
                closing = ENV_QUOTED[quote].match(content, 1)
                if closing is None:
                    open_quote = quote
                else:
                    raw_value = content[closing.end():]
            if match[1] != variable:
                result.append(line)
                continue
            if open_quote is not None:
                raise UserError("cannot replace a multiline env-file assignment")
            # Preserve inline comments on the replaced assignment too.
            comment = ENV_COMMENT.search(raw_value)
            if not replaced:
                ending = line[len(line.rstrip(b"\r\n")):]
                result.append(assignment + (comment[0] if comment else b"") + ending)
                replaced = True
            elif comment:
                result.append(comment[0] + line[len(line.rstrip(b"\r\n")):])
        if not replaced:
            ending = b"\r\n" if b"\r\n" in original else b"\n"
            if original and not original.endswith(b"\n"):
                result.append(ending)
            result.append(assignment + ending)
        atomic_write(path, b"".join(result), mode)


def inject_k8s(resource, key, kubectl, value):
    namespace, name = resource.split("/")
    command = [kubectl, "-n", namespace]
    data = {key: encoded(value.encode("utf-8"))}

    def run(args, payload=None, capture=False):
        return subprocess.run(
            command + args,
            input=json.dumps(payload).encode("utf-8") if payload is not None else b"",
            stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )

    def patch():
        return run(
            ["patch", "secret", name, "--type=merge", "--patch-file=/dev/stdin"],
            {"data": data},
        )

    existing = run(["get", "secret", name, "--ignore-not-found", "-o", "name"], capture=True)
    if existing.returncode == 0:
        if existing.stdout.strip():
            if patch().returncode == 0:
                return
        else:
            manifest = {
                "apiVersion": "v1",
                "kind": "Secret",
                "metadata": {"namespace": namespace, "name": name},
                "data": data,
            }
            if run(["create", "-f", "-"], manifest).returncode == 0:
                return
            # Another writer may have created the Secret since the GET.
            if patch().returncode == 0:
                return
    raise UserError("Kubernetes Secret injection failed")


def inject_github(repo, key, environment, gh, value):
    command = [gh, "secret", "set", key, "--repo", repo]
    if environment is not None:
        command.extend(["--env", environment])
    try:
        subprocess.run(
            command,
            input=value.encode("utf-8"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        raise UserError("GitHub Actions secret injection failed") from None


def target(entry):
    if not isinstance(entry, dict):
        raise UserError("invalid injection target")
    name = secret_name(entry.get("name"))
    if set(entry) == {"name", "env_file", "var"}:
        path, var = entry["env_file"], entry["var"]
        if not isinstance(path, str) or not path or not isinstance(var, str) or not ENV_VAR.fullmatch(var):
            raise UserError("invalid env-file target")
        return name, inject_env, (path, var)
    if {"name", "k8s_secret", "key"} <= set(entry) <= {"name", "k8s_secret", "key", "kubectl"}:
        resource, key = entry["k8s_secret"], entry["key"]
        kubectl = entry.get("kubectl", "kubectl")
        if not isinstance(resource, str) or resource.count("/") != 1:
            raise UserError("invalid Kubernetes Secret target")
        namespace, resource_name = resource.split("/")
        if (
            not DNS_LABEL.fullmatch(namespace)
            or len(resource_name) > 253
            or not all(DNS_LABEL.fullmatch(part) for part in resource_name.split("."))
            or not isinstance(key, str) or key in {".", ".."} or not K8S_KEY.fullmatch(key)
            or not isinstance(kubectl, str) or not kubectl
        ):
            raise UserError("invalid Kubernetes Secret target")
        return name, inject_k8s, (resource, key, kubectl)
    if {"name", "github_secret"} <= set(entry) <= {"name", "github_secret", "github_env", "gh"}:
        resource = entry["github_secret"]
        environment = entry.get("github_env")
        gh = entry.get("gh", "gh")
        if not isinstance(resource, str) or resource.count(":") != 1:
            raise UserError("invalid GitHub Actions secret target")
        repo, key = resource.split(":")
        owner, separator, repo_name = repo.partition("/")
        if (
            not separator
            or len(owner) > 39 or not GITHUB_OWNER.fullmatch(owner)
            or repo_name in {".", ".."} or not GITHUB_REPO.fullmatch(repo_name)
            or not ENV_VAR.fullmatch(key) or key.upper().startswith("GITHUB_")
            or not isinstance(gh, str) or not gh or "\0" in gh
        ):
            raise UserError("invalid GitHub Actions secret target")
        if "github_env" in entry and (
            not isinstance(environment, str) or not GITHUB_ENV.fullmatch(environment)
        ):
            raise UserError("invalid GitHub Actions environment")
        return name, inject_github, (repo, key, environment, gh)
    raise UserError("invalid injection target")


def make_parser():
    parser = Parser(prog="nsecret", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("init", "list"):
        sub.add_parser(command)
    for command in ("add", "generate", "remove", "verify", "inject"):
        child = sub.add_parser(command)
        child.add_argument("name", type=secret_name)
        if command in ("add", "generate"):
            child.add_argument("--force", action="store_true")
        if command == "add":
            child.add_argument("--stdin", action="store_true")
        if command == "generate":
            child.add_argument("--length", type=int, default=32)
            child.add_argument("--alphabet", choices=("hex", "urlsafe"), default="hex")
        if command == "inject":
            destination = child.add_mutually_exclusive_group(required=True)
            destination.add_argument("--env-file")
            destination.add_argument("--k8s-secret")
            destination.add_argument("--github-secret")
            child.add_argument("--var")
            child.add_argument("--key")
            child.add_argument("--kubectl")
            child.add_argument("--github-env")
            child.add_argument("--gh")
    sub.add_parser("inject-batch").add_argument("file", type=Path)
    return parser


def injection_targets(args):
    if args.command == "inject-batch":
        plan = json.loads(args.file.read_bytes())
        if not isinstance(plan, list) or not plan:
            raise UserError("batch must be a nonempty JSON list")
        return [target(entry) for entry in plan]
    entry = {"name": args.name}
    for field in (
        "env_file", "var", "k8s_secret", "key", "kubectl", "github_secret", "github_env", "gh"
    ):
        value = getattr(args, field)
        if value is not None:
            entry[field] = value
    return [target(entry)]


def read_stdin():
    if sys.stdin.isatty():
        raise UserError("--stdin requires input from a pipe or file")
    value = sys.stdin.buffer.read()
    if value.endswith(b"\r\n"):
        value = value[:-2]
    else:
        value = value.removesuffix(b"\n")
    return value.decode("utf-8")


def execute(args, store):
    match args.command:
        case "init":
            initialize(store)
        case "add" | "generate":
            if args.command == "add":
                value = (
                    read_stdin()
                    if args.stdin
                    else confirmed("Secret value: ")
                )
            else:
                if not 1 <= args.length <= 65536:
                    raise UserError("length must be between 1 and 65536")
                alphabet = (
                    "0123456789abcdef" if args.alphabet == "hex"
                    else "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
                )
                value = "".join(secrets.choice(alphabet) for _ in range(args.length))
            save_secret(store, args.name, value, args.force)
            if args.command == "generate":
                print(args.name)
        case "list":
            list_secrets(store)
        case "remove":
            path = store / f"{args.name}.json"
            if not path.exists():
                raise UserError("secret does not exist")
            path.unlink()
        case "verify":
            value = decrypt(store, args.name, unlock(store))
            print(f"ok {len(value)}")
        case "inject" | "inject-batch":
            targets = injection_targets(args)
            private = unlock(store)
            names = dict.fromkeys(name for name, _, _ in targets)
            values = {name: decrypt(store, name, private) for name in names}
            for name, inject, parameters in targets:
                inject(*parameters, values[name])


def main(argv=None):
    try:
        args = make_parser().parse_args(argv)
        with open_store(create=args.command == "init") as store:
            execute(args, store)
        return 0
    except DecryptionError:
        print("decryption failed", file=sys.stderr)
        return 2
    except UserError as error:
        print(error, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("cancelled", file=sys.stderr)
        return 1
    except Exception:
        # I/O and parsing exceptions can contain sensitive input. Never render them.
        print("operation failed", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
