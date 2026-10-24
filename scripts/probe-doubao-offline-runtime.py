"""Run supplied WAV fixtures through the complete local native worker."""

import argparse
from collections import deque
import json
from pathlib import Path
import queue
import struct
import subprocess
import threading
import time
import wave


def send_frame(process: subprocess.Popen, kind: int, payload: bytes = b"") -> None:
    """Write one complete binary protocol frame.

    Args:
        process: Running native worker with its stdin pipe open.
        kind: Protocol frame kind, from begin through shutdown.
        payload: PCM or context bytes appropriate to the frame kind.
    """
    process.stdin.write(struct.pack("<BI", kind, len(payload)) + payload)
    process.stdin.flush()


def load_audio(path: Path, maximum_seconds: float) -> bytes:
    """Read a bounded existing 16 kHz mono PCM16 WAV without recording audio.

    Args:
        path: WAV fixture supplied on the command line.
        maximum_seconds: Upper duration bound for this diagnostic run.

    Returns:
        Raw, sample-aligned PCM bytes.
    """
    with wave.open(str(path), "rb") as source:
        if (source.getframerate(), source.getnchannels(), source.getsampwidth()) != (16000, 1, 2):
            raise ValueError(f"Expected 16 kHz mono PCM16 WAV: {path}")
        if source.getcomptype() != "NONE" or not 0 < source.getnframes() <= maximum_seconds * 16000:
            raise ValueError(f"Invalid, empty or over-duration WAV: {path}")
        data = source.readframes(source.getnframes())
        if len(data) != source.getnframes() * 2:
            raise ValueError(f"Truncated WAV: {path}")
        return data


def aggregate_snapshots(snapshots: list[dict]) -> list[dict]:
    """Retain finalized time ranges while replacing each interim snapshot.

    Args:
        snapshots: Ordered native transcript events for one recognition session.

    Returns:
        Finalized segments ordered by start time.

    Raises:
        ValueError: A timestamp is invalid or a completed session still has partials.
    """
    confirmed = {}
    partial = []
    for record in snapshots:
        partial = []
        for item in record["event"].get("payload", {}).get("results", []):
            start = item["start_time"]
            end = item["end_time"]
            if not 0 <= start <= end:
                raise ValueError("Invalid native segment timestamps")
            if item.get("is_interim"):
                partial.append(item)
            else:
                # Native index is reused as 0, including within the same payload.
                confirmed[round(start * 1000)] = item
    if partial:
        raise ValueError("Completed session still contains interim segments")
    return [confirmed[key] for key in sorted(confirmed)]


def run(args: argparse.Namespace) -> dict:
    """Measure real audio-to-text behavior and save bounded event evidence.

    Args:
        args: Runtime, fixtures, timeouts, pacing and output configuration.

    Returns:
        Structured recognition, lifecycle and timing evidence for all sessions.
    """
    command = [str(args.runtime_directory / "bin/MyTypeDoubaoWorker"),
               "--runtime-directory", str(args.runtime_directory)]
    events = deque(maxlen=args.maximum_events)
    signals = queue.Queue(maxsize=args.maximum_events)
    reader_errors = []
    began = time.monotonic()
    output = {"command": command, "paced": args.pace, "sessions": [], "events": []}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    stderr_path = args.output.with_suffix(".stderr.txt")
    with stderr_path.open("wb") as stderr:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr)

        def read_events() -> None:
            """Continuously drain stdout and bound retained evidence in memory."""
            try:
                while True:
                    line = process.stdout.readline(args.maximum_line_bytes + 1)
                    if not line:
                        signals.put_nowait({"type": "eof"})
                        break
                    if len(line) > args.maximum_line_bytes or not line.endswith(b"\n"):
                        raise ValueError("Worker output line exceeds its protocol limit")
                    event = json.loads(line)
                    record = {"seconds_since_launch": time.monotonic() - began, "event": event}
                    events.append(record)
                    if event.get("type") != "transcript":
                        signals.put_nowait(record)
            except Exception as error:
                reader_errors.append(str(error))
                process.kill()

        reader = threading.Thread(target=read_events, daemon=True)
        reader.start()

        def wait_for(kind: str, timeout: float) -> dict:
            """Await a lifecycle event while surfacing terminal errors immediately."""
            deadline = time.monotonic() + timeout
            while True:
                record = signals.get(timeout=max(0.001, deadline - time.monotonic()))
                event = record.get("event", record)
                if event.get("type") in {"error", "eof"}:
                    raise RuntimeError(json.dumps(event, ensure_ascii=False))
                if event.get("type") == kind:
                    return record

        total_timeout = args.startup_timeout + sum(
            len(load_audio(path, args.maximum_audio_seconds)) / 32000 for path in args.wav
        ) + len(args.wav) * args.final_timeout + args.shutdown_timeout
        watchdog = threading.Timer(total_timeout, process.kill)
        watchdog.start()
        try:
            initialized = wait_for("initialized", args.startup_timeout)
            output["initialized_seconds"] = initialized["seconds_since_launch"]
            context = {"set_context": {"hotwords": [{"word": word, "class": "other"} for word in args.hotword]}}
            for index, path in enumerate(args.wav):
                data = load_audio(path, args.maximum_audio_seconds)
                session = {"index": index, "fixture": str(path), "audio_seconds": len(data) / 32000}
                begin = time.monotonic() - began
                send_frame(process, 1, json.dumps(context, ensure_ascii=False).encode())
                ready = wait_for("ready", args.startup_timeout)
                session["begin_to_ready_seconds"] = ready["seconds_since_launch"] - begin
                audio_start = time.monotonic()
                for offset in range(0, len(data), args.chunk_bytes):
                    packet = data[offset:offset + args.chunk_bytes]
                    if args.pace:
                        delay = audio_start + (offset + len(packet)) / 32000 - time.monotonic()
                        if delay > 0:
                            time.sleep(delay)
                    send_frame(process, 2, packet)
                audio_end = time.monotonic() - began
                send_frame(process, 3)
                completed = wait_for("completed", args.final_timeout)
                snapshots = [record for record in events if record["seconds_since_launch"] >= begin
                             and record["event"].get("type") == "transcript"]
                partial = next((record for record in snapshots if any(
                    item.get("text") and item.get("is_interim")
                    for item in record["event"].get("payload", {}).get("results", []))), None)
                finals = [record for record in snapshots if record["event"].get("final")]
                if not finals:
                    raise RuntimeError("Worker completed without a final transcript snapshot")
                segments = aggregate_snapshots(snapshots)
                text = "".join(item.get("text", "") for item in segments)
                if not text:
                    raise RuntimeError("Expected nonempty finalized segments")
                session.update({"text": text, "final_after_audio_seconds": completed["seconds_since_launch"] - audio_end,
                                "first_partial_after_audio_start_seconds": partial["seconds_since_launch"] - (audio_start - began) if partial else None,
                                "finalized_segments": segments})
                output["sessions"].append(session)
            send_frame(process, 5)
            process.stdin.close()
            output["returncode"] = process.wait(timeout=args.shutdown_timeout)
            if output["returncode"] != 0:
                raise RuntimeError(f"Worker exited with {output['returncode']}")
        except Exception as error:
            output["error"] = str(error)
            raise
        finally:
            watchdog.cancel()
            if process.poll() is None:
                process.kill()
                process.wait(timeout=args.shutdown_timeout)
            reader.join(timeout=args.shutdown_timeout)
            output.update({"returncode": process.returncode, "reader_errors": reader_errors,
                           "events": list(events), "stderr_path": str(stderr_path),
                           "wall_seconds": time.monotonic() - began})
            args.output.write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n")
    if reader_errors:
        raise RuntimeError("; ".join(reader_errors))
    return output


def main() -> None:
    """Parse explicit paths and use bounded defaults for a local diagnostic run."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-directory", type=Path, default=Path.home() / "Library/Application Support/Type4Me/doubao-offline")
    parser.add_argument("--wav", type=Path, action="append", required=True)
    parser.add_argument("--hotword", action="append", default=[])
    parser.add_argument("--pace", action="store_true")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--chunk-bytes", type=int, default=6400)
    parser.add_argument("--maximum-events", type=int, default=4096)
    parser.add_argument("--maximum-line-bytes", type=int, default=2 * 1024 * 1024)
    parser.add_argument("--maximum-audio-seconds", type=float, default=600)
    parser.add_argument("--startup-timeout", type=float, default=30)
    parser.add_argument("--final-timeout", type=float, default=30)
    parser.add_argument("--shutdown-timeout", type=float, default=10)
    args = parser.parse_args()
    if not 0 < args.chunk_bytes <= 1024 * 1024 or args.chunk_bytes % 2:
        parser.error("chunk-bytes must be an even value between 2 and 1048576")
    if args.maximum_events < 16 or args.maximum_line_bytes < 1024 or any(value <= 0 for value in [
            args.startup_timeout, args.final_timeout, args.shutdown_timeout, args.maximum_audio_seconds]):
        parser.error("Limits and timeouts must be positive and sufficient for protocol records")
    result = run(args)
    print(json.dumps({key: result[key] for key in ["initialized_seconds", "sessions", "returncode", "reader_errors"]}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
