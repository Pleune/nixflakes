"""pi-run — drive the pi coding agent (mitchpi) non-interactively.

Launches `pi --mode json` as a subprocess, streams readable progress to
stderr, and prints the final assistant text to stdout. Exit code is 1 if
the run aborted or the provider errored, otherwise pi's exit code.

Usage: pi-run [--workdir DIR] [--session-id ID] [--model PATTERN] -- "prompt text"
Any other flags are passed through to pi verbatim.
"""
import json
import os
import subprocess
import sys

PI = os.environ.get("PI_BIN", "pi")


def emit(msg):
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


def main():
    argv = sys.argv[1:]
    workdir = os.getcwd()
    passthrough = []
    prompt = None

    i = 0
    rest = []
    while i < len(argv):
        a = argv[i]
        if a == "--workdir":
            workdir = argv[i + 1]
            i += 2
        elif a == "--":
            rest = argv[i + 1:]
            break
        else:
            passthrough.append(a)
            i += 1
    if rest:
        prompt = " ".join(rest)

    if prompt is None:
        emit("usage: pi-run [--workdir DIR] [pi flags...] -- \"prompt\"")
        return 2

    # Default to the local Strata endpoint (Gyro-M on the ai host; the same
    # server Hermes itself runs on, declared in platforms/ai.nix and mirrored
    # for pi by ~/.pi/agent/models.json from /etc/pi/models.json). Pass
    # --provider/--model explicitly to use anything else.
    defaults = []
    if not any(a.startswith("--provider") or a.startswith("--model") for a in passthrough):
        defaults = [
            "--provider", "strata",
            "--model", os.environ.get("PI_RUN_MODEL", "strata/qwen3.8-flash-next-gyro-gyro-m"),
        ]

    cmd = [PI, "--mode", "json"] + defaults + passthrough + ["--", prompt]
    proc = subprocess.Popen(
        cmd,
        cwd=workdir,
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        text=True,
        bufsize=1,
    )

    final_text = ""
    aborted = False
    errored = False
    try:
        for line in proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            t = ev.get("type")
            if t == "toolcall_end":
                tc = ev.get("toolCall") or {}
                args = json.dumps(tc.get("args") or {})[:160]
                emit(f"[tool] {tc.get('name')} {args}")
            elif t == "message_end":
                msg = ev.get("message") or {}
                if msg.get("role") == "assistant":
                    texts = [
                        b.get("text", "")
                        for b in msg.get("content", [])
                        if isinstance(b, dict) and b.get("type") == "text"
                    ]
                    final_text = "\n".join(texts)
                    stop = msg.get("stopReason")
                    if stop and stop not in ("endTurn", "stop", "stopSequence"):
                        errored = True
                        emit(f"[assistant error] stopReason={stop}")
                    snippet = final_text.replace("\n", " ")[:120]
                    if snippet:
                        emit(f"[assistant] {snippet}")
            elif t == "agent_settled":
                aborted = bool(ev.get("aborted"))
            elif t == "turn_end":
                pass
    except BrokenPipeError:
        pass
    finally:
        rc = proc.wait()

    if aborted:
        emit("[pi-run] run aborted")
    if final_text:
        print(final_text)
    if aborted or errored:
        return 1
    return rc if rc != 0 and not final_text else (rc if rc else 0)


if __name__ == "__main__":
    sys.exit(main())
