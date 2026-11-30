import argparse
import json
import pathlib
import tomllib


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--kind", choices=("codex", "faqiao"), required=True)
    parser.add_argument("--path", type=pathlib.Path, required=True)
    args = parser.parse_args()

    data = tomllib.loads(args.path.read_text(encoding="utf-8"))
    if args.kind == "codex":
        if data.get("approval_policy") != "never":
            raise SystemExit(
                f"approval_policy is {data.get('approval_policy')!r}, expected 'never'"
            )
        result = {"kind": args.kind, "approval_policy": "never"}
    else:
        whitelist = data.get("ipc", {}).get("foreground_whitelist", [])
        missing = [
            entry
            for entry in ("codex.exe", "openconsole.exe")
            if entry not in whitelist
        ]
        if missing:
            raise SystemExit(f"foreground whitelist missing: {missing}")
        result = {
            "kind": args.kind,
            "foreground_whitelist": whitelist,
        }

    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
