import argparse
import json
import pathlib
import sqlite3
import urllib.parse


def connect(
    path: pathlib.Path,
    readonly: bool,
    *,
    immutable: bool = False,
) -> sqlite3.Connection:
    mode = "ro" if readonly else "rw"
    uri_path = urllib.parse.quote(path.resolve().as_posix(), safe="/:")
    query = f"mode={mode}&immutable=1" if immutable else f"mode={mode}"
    connection = sqlite3.connect(f"file:{uri_path}?{query}", uri=True)
    connection.execute("PRAGMA busy_timeout = 5000")
    return connection


def scan_database(
    database: pathlib.Path,
    expected: dict[str, dict[str, str]],
) -> tuple[dict, list[tuple[int, bytes, bytes]]]:
    connection = connect(database, readonly=True, immutable=True)
    try:
        integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
        rows = connection.execute(
            "SELECT version, checksum FROM _sqlx_migrations ORDER BY version"
        ).fetchall()
    finally:
        connection.close()

    changes = []
    unknown = []
    states = []
    expected_versions = {int(version) for version in expected}
    actual_versions = {int(version) for version, _ in rows}
    for version in sorted(expected_versions - actual_versions):
        unknown.append(f"missing migration {version}")
    for version in sorted(actual_versions - expected_versions):
        unknown.append(f"unexpected migration {version}")

    for version, checksum in rows:
        actual = bytes(checksum).hex().upper()
        row = expected.get(str(version))
        if row is None:
            continue
        if actual == row["lf"]:
            states.append({"version": version, "state": "lf"})
        elif actual == row["crlf"]:
            states.append({"version": version, "state": "crlf"})
            changes.append((version, bytes(checksum), bytes.fromhex(row["lf"])))
        else:
            states.append({"version": version, "state": "unknown"})
            unknown.append(
                f"unknown checksum for migration {version}: {actual}"
            )

    summary = {
        "database": str(database),
        "integrity": integrity,
        "rowCount": len(rows),
        "lfCount": sum(1 for row in states if row["state"] == "lf"),
        "crlfCount": sum(1 for row in states if row["state"] == "crlf"),
        "unknownCount": sum(1 for row in states if row["state"] == "unknown"),
    }
    return summary, unknown, changes


def backup_database(source: pathlib.Path, destination: pathlib.Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    source_connection = connect(source, readonly=True)
    destination_connection = sqlite3.connect(destination)
    try:
        source_connection.backup(destination_connection)
    finally:
        destination_connection.close()
        source_connection.close()


def apply_changes(database: pathlib.Path, changes: list[tuple[int, bytes, bytes]]) -> None:
    connection = connect(database, readonly=False)
    try:
        connection.execute("BEGIN IMMEDIATE")
        for version, old_checksum, new_checksum in changes:
            cursor = connection.execute(
                "UPDATE _sqlx_migrations SET checksum = ? WHERE version = ? AND checksum = ?",
                (new_checksum, version, old_checksum),
            )
            if cursor.rowcount != 1:
                raise RuntimeError(
                    f"Expected to update migration {version} in {database}, "
                    f"but updated {cursor.rowcount} rows"
                )
        connection.commit()
        connection.execute("PRAGMA wal_checkpoint(FULL)")
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--codex-home", type=pathlib.Path, required=True)
    parser.add_argument("--manifest", type=pathlib.Path, required=True)
    parser.add_argument("--mode", choices=("check", "apply"), default="check")
    parser.add_argument("--backup-dir", type=pathlib.Path)
    args = parser.parse_args()

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    plans = []
    errors = []
    for database_name, expected in manifest.items():
        database = args.codex_home / database_name
        if not database.exists():
            errors.append(f"database not found: {database}")
            continue
        summary, unknown, changes = scan_database(database, expected)
        if summary["integrity"] != "ok":
            errors.append(f"integrity check failed for {database}: {summary['integrity']}")
        errors.extend(f"{database_name}: {message}" for message in unknown)
        plans.append(
            {
                "database": database,
                "summary": summary,
                "changes": changes,
            }
        )

    result = {
        "mode": args.mode,
        "databases": [plan["summary"] for plan in plans],
        "errors": errors,
        "totalRows": sum(plan["summary"]["rowCount"] for plan in plans),
        "totalCrlf": sum(plan["summary"]["crlfCount"] for plan in plans),
        "totalLf": sum(plan["summary"]["lfCount"] for plan in plans),
    }

    if errors:
        result["status"] = "rejected"
        print(json.dumps(result, indent=2))
        raise SystemExit(2)

    if args.mode == "check":
        result["status"] = "compatible"
        print(json.dumps(result, indent=2))
        return

    if args.backup_dir is None:
        raise SystemExit("--backup-dir is required in apply mode")
    args.backup_dir.mkdir(parents=True, exist_ok=True)

    for plan in plans:
        database = plan["database"]
        backup_database(database, args.backup_dir / database.name)
        if plan["changes"]:
            apply_changes(database, plan["changes"])

    for plan in plans:
        refreshed, unknown, changes = scan_database(
            plan["database"], manifest[plan["database"].name]
        )
        if unknown or changes or refreshed["integrity"] != "ok":
            raise RuntimeError(
                f"Post-repair verification failed for {plan['database']}: "
                f"{unknown}; pending={len(changes)}; integrity={refreshed['integrity']}"
            )

    result["status"] = "repaired"
    result["backupDir"] = str(args.backup_dir)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
