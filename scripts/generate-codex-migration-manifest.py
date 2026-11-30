import argparse
import hashlib
import json
import pathlib
import re


DB_DIRECTORIES = {
    "goals_1.sqlite": "goals_migrations",
    "logs_2.sqlite": "logs_migrations",
    "memories_1.sqlite": "memory_migrations",
    "queue_1.sqlite": "queue_migrations",
    "state_5.sqlite": "migrations",
    "thread_history_1.sqlite": "thread_history_migrations",
}


def sha384(data: bytes) -> str:
    return hashlib.sha384(data).hexdigest().upper()


def lf_bytes(data: bytes) -> bytes:
    return data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")


def crlf_bytes(data: bytes) -> bytes:
    return lf_bytes(data).replace(b"\n", b"\r\n")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo-root", type=pathlib.Path, default=pathlib.Path.cwd())
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()

    state_root = args.repo_root / "codex-rs" / "state"
    manifest = {}
    for database, directory_name in DB_DIRECTORIES.items():
        rows = {}
        directory = state_root / directory_name
        for path in sorted(directory.glob("*.sql")):
            match = re.match(r"^(\d+)_", path.name)
            if not match:
                raise RuntimeError(f"Migration filename has no version prefix: {path}")
            version = int(match.group(1))
            data = path.read_bytes()
            rows[str(version)] = {
                "lf": sha384(lf_bytes(data)),
                "crlf": sha384(crlf_bytes(data)),
            }
        manifest[database] = rows

    text = json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(text, encoding="utf-8")
    else:
        print(text, end="")


if __name__ == "__main__":
    main()
