import argparse
import json
import pathlib
import tomllib


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("path", type=pathlib.Path)
    args = parser.parse_args()

    data = tomllib.loads(args.path.read_text(encoding="utf-8"))
    root_keys = [
        "model",
        "model_provider",
        "forced_login_method",
        "model_reasoning_effort",
        "approval_policy",
        "sandbox_mode",
        "web_search",
        "default_permissions",
    ]
    result = {key: data.get(key) for key in root_keys}
    result["features"] = {
        key: value
        for key, value in data.get("features", {}).items()
        if key
        in {
            "daemon_auto_start",
            "api_key_model_discovery",
            "tui_extensions_statusline",
        }
    }
    result["sandbox_workspace_write"] = data.get("sandbox_workspace_write")
    result["windows"] = data.get("windows")
    result["tui"] = {
        key: value
        for key, value in data.get("tui", {}).items()
        if key
        in {
            "vim_mode_default",
            "screen_reader_detection_done",
            "status_line",
            "status_line_use_colors",
        }
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
