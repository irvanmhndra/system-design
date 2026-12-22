#!/usr/bin/env python3
"""Small correctness-aware load exercise, not a production capacity benchmark."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import platform
import statistics
import time
import uuid

from demo import request


def percentile(values, fraction):
    return sorted(values)[max(0, math.ceil(len(values) * fraction) - 1)]


def scenario(writers, messages, shared):
    suffix = uuid.uuid4().hex[:8]
    users = [request("POST", "/v1/users", body={"handle": f"load_{suffix}_{i}"}, status=201)
             for i in range(writers)]
    admin = users[0]["token"]
    guild = request("POST", "/v1/guilds", admin, {"name": "Load exercise " + suffix}, 201)["id"]
    for user in users[1:]:
        request("PUT", f"/v1/guilds/{guild}/members/{user['user']['id']}", admin, {"role": "member"})
    channels = [request("POST", f"/v1/guilds/{guild}/channels", admin,
                        {"name": f"channel-{i}"}, 201)["id"]
                for i in range(1 if shared else writers)]

    def write(index):
        channel = channels[0 if shared else index]
        latencies = []
        for number in range(messages):
            start = time.perf_counter()
            request("POST", f"/v1/channels/{channel}/messages", users[index]["token"],
                    {"body": f"writer {index}, message {number}", "client_nonce": str(uuid.uuid4())}, 201)
            latencies.append((time.perf_counter() - start) * 1000)
        return latencies

    start = time.perf_counter()
    with ThreadPoolExecutor(max_workers=writers) as executor:
        timings = [latency for group in executor.map(write, range(writers)) for latency in group]
    elapsed = time.perf_counter() - start
    for channel in channels:
        seqs = []
        after = "0"
        while True:
            page = request("GET", f"/v1/channels/{channel}/messages?after={after}&limit=100", admin)
            seqs.extend(int(message["seq"]) for message in page["messages"])
            if page["next_cursor"] is None:
                break
            after = page["next_cursor"]
        expected = writers * messages if shared else messages
        assert seqs == list(range(1, expected + 1)), "missing, duplicated or unordered committed messages"
    return {
        "scenario": "one_hot_channel" if shared else "one_channel_per_writer",
        "writers": writers, "accepted_messages": len(timings),
        "elapsed_seconds": round(elapsed, 3),
        "accepted_messages_per_second": round(len(timings) / elapsed, 2),
        "http_latency_ms": {"p50": round(statistics.median(timings), 2),
                            "p95": round(percentile(timings, .95), 2),
                            "p99": round(percentile(timings, .99), 2)},
        "history_verified": True,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--writers", type=int, default=8)
    parser.add_argument("--messages", type=int, default=25)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if not 1 <= args.writers <= 32 or not 1 <= args.messages <= 60:
        parser.error("writers must be 1–32; messages 1–60 to stay within per-user quota")
    report = {
        "note": "Local smoke load; includes Python HTTP client overhead. Not production capacity.",
        "platform": platform.platform(),
        "results": [scenario(args.writers, args.messages, True),
                    scenario(args.writers, args.messages, False)],
    }
    text = json.dumps(report, indent=2)
    print(text)
    if args.output:
        args.output.write_text(text + "\n")


if __name__ == "__main__":
    main()
