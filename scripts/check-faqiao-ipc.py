import argparse
import json
import socket


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=41234)
    parser.add_argument("--timeout", type=float, default=2.0)
    args = parser.parse_args()

    chunks = []
    with socket.create_connection((args.host, args.port), timeout=args.timeout) as stream:
        stream.sendall(b"PING\nHELLO codex-vim 1\n")
        stream.settimeout(args.timeout)
        while True:
            try:
                data = stream.recv(4096)
            except socket.timeout:
                break
            if not data:
                break
            chunks.append(data)

    print(
        json.dumps(
            {
                "host": args.host,
                "port": args.port,
                "response": b"".join(chunks).decode("utf-8", "replace"),
            },
            ensure_ascii=False,
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
