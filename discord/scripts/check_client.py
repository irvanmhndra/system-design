#!/usr/bin/env python3
"""End-to-end terminal-client check. Start the API and build examples first."""
import os
from pathlib import Path
import queue
import subprocess
import threading
import time
import uuid

from demo import request


def start_client(token, channel, after="0"):
    binary = Path(__file__).resolve().parents[1] / "target/debug/examples/chat"
    env = dict(os.environ, CHAT_TOKEN=token, CHANNEL_ID=channel, AFTER_SEQ=after)
    process = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True, env=env, bufsize=1)
    output = queue.Queue()
    def drain():
        for line in process.stdout:
            output.put(line.rstrip())
    threading.Thread(target=drain, daemon=True).start()
    return process, output


def wait_line(output, prefix, body):
    line = output.get(timeout=10)
    assert line.startswith(prefix) and body in line, line


def stop(process):
    if process.poll() is None:
        process.stdin.write("/quit\n")
        process.stdin.flush()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
            raise AssertionError("terminal client did not exit")
    assert process.returncode == 0, process.stderr.read()


def main():
    suffix = uuid.uuid4().hex[:8]
    alice = request("POST", "/v1/users", body={"handle": "writer_" + suffix}, status=201)
    bob = request("POST", "/v1/users", body={"handle": "reader_" + suffix}, status=201)
    at, bt = alice["token"], bob["token"]
    guild = request("POST", "/v1/guilds", at, {"name": "Terminal client test"}, 201)["id"]
    request("PUT", f"/v1/guilds/{guild}/members/{bob['user']['id']}", at, {"role": "member"})
    channel = request("POST", f"/v1/guilds/{guild}/channels", at, {"name": "general"}, 201)["id"]
    path = f"/v1/channels/{channel}/messages"
    process, output = start_client(bt, channel)
    try:
        for _ in range(50):
            members = request("GET", f"/v1/guilds/{guild}/members", at)["members"]
            if any(m["id"] == bob["user"]["id"] and m["online"] for m in members):
                break
            time.sleep(0.1)
        else:
            raise AssertionError("client never connected")
        request("POST", path, at, {"body": "live delivery", "client_nonce": str(uuid.uuid4())}, 201)
        wait_line(output, "[1]", "live delivery")
    finally:
        stop(process)

    request("POST", path, at, {"body": "posted while offline", "client_nonce": str(uuid.uuid4())}, 201)
    process, output = start_client(bt, channel, after="1")
    try:
        wait_line(output, "[2]", "posted while offline")
        process.stdin.write("posted from terminal\n")
        process.stdin.flush()
        wait_line(output, "[3]", "posted from terminal")
    finally:
        stop(process)
    assert output.empty(), "unexpected duplicate terminal output"
    print("PASS: terminal live delivery, offline recovery, HTTP posting, deduplication, clean exit")


if __name__ == "__main__":
    main()
