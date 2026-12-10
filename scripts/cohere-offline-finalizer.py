#!/usr/bin/env python3
"""MyType opt-in local Mandarin finalizer, using an already-installed MLX model."""
import argparse
import hmac
import json
import os
from pathlib import Path
import secrets
import signal
from http.server import BaseHTTPRequestHandler, HTTPServer

os.environ["HF_HUB_OFFLINE"] = "1"

MAX_BYTES = 60 * 16000 * 2


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", required=True, type=Path)
    p.add_argument("--endpoint", required=True, type=Path)
    args = p.parse_args()
    os.umask(0o077)
    endpoint = args.endpoint
    endpoint.unlink(missing_ok=True)
    print("Loading Cohere runtime", flush=True)
    import mlx.core as mx
    import numpy as np
    from mlx_audio.stt import load
    print("Loading Cohere weights", flush=True)
    model = load(str(args.model.resolve()), strict=True)
    mx.eval(model.parameters())
    model.generate(mx.zeros((16_000,)), language="zh", max_tokens=2, word_timestamps=False)
    token = secrets.token_hex(32)

    def stop(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def setup(self):
            super().setup()
            self.connection.settimeout(2)

        def do_POST(self):
            auth = self.headers.get("Authorization", "").encode("utf-8")
            if self.path != "/transcribe" or not hmac.compare_digest(auth, f"Bearer {token}".encode()):
                self.send_error(404)
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                size = 0
            if not (0 < size <= MAX_BYTES and size % 2 == 0):
                self.send_error(400)
                return
            try:
                pcm = self.rfile.read(size)
                if len(pcm) != size:
                    return
                audio = mx.array(np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768)
                text = model.generate(audio, language="zh", transcript_mode="verbatim",
                                      word_timestamps=False).text
                body = json.dumps({"text": text}, ensure_ascii=False).encode()
            except Exception:
                self.send_error(500)
                return
            try:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        tmp = endpoint.with_suffix(".tmp")
        tmp.write_text(json.dumps({"port": server.server_port, "token": token}))
        tmp.replace(endpoint)
        print("Cohere finalizer ready", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            endpoint.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
