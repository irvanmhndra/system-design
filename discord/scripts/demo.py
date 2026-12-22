#!/usr/bin/env python3
"""Exercise the running API using only Python's standard library."""
import json
import os
import urllib.error
import urllib.request
import uuid

BASE = os.environ.get("API_URL", "http://127.0.0.1:8099").rstrip("/")


def request(method, path, token=None, body=None, status=200):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as response:
            assert response.status == status, response.status
            raw = response.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"{method} {path}: {exc.code} {exc.read().decode()}") from exc


def main():
    suffix = uuid.uuid4().hex[:8]
    alice = request("POST", "/v1/users", body={"handle": "alice_" + suffix}, status=201)
    bob = request("POST", "/v1/users", body={"handle": "bob_" + suffix}, status=201)
    at, bt = alice["token"], bob["token"]
    guild = request("POST", "/v1/guilds", at, {"name": "Rust learning club"}, 201)["id"]
    request("PUT", f"/v1/guilds/{guild}/members/{bob['user']['id']}", at, {"role": "member"})
    channel = request("POST", f"/v1/guilds/{guild}/channels", at, {"name": "general"}, 201)["id"]
    path = f"/v1/channels/{channel}"
    body = {"body": f"@{bob['user']['handle']} welcome to the Rust gateway!", "client_nonce": str(uuid.uuid4())}
    original = request("POST", path + "/messages", at, body, 201)
    retry = request("POST", path + "/messages", at, body)
    assert original == retry, "nonce retry created a different message"
    history = request("GET", path + "/messages?after=0", bt)
    assert len(history["messages"]) == 1
    inbox = request("GET", "/v1/notifications?unread=true", bt)
    assert len(inbox["notifications"]) == 1
    found = request("GET", path + "/search?q=rust%20gateway", bt)
    assert found["messages"][0]["seq"] == "1"
    request("PUT", path + "/read", bt, {"seq": "1"})
    request("PUT", f"/v1/notifications/{inbox['notifications'][0]['id']}/read", bt, status=204)
    channels = request("GET", f"/v1/guilds/{guild}/channels", bt)
    assert channels["channels"][0]["unread_count"] == "0"
    print("PASS: roles, posting, retry deduplication, catch-up, offline mentions, search, read cursors")
    print(json.dumps({"guild_id": guild, "channel_id": channel,
                      "alice_handle": alice["user"]["handle"], "bob_handle": bob["user"]["handle"]}, indent=2))
    if os.environ.get("SHOW_DEMO_TOKENS") == "1":
        print("Demo credentials (local use only):")
        print(f"ALICE_TOKEN={at}\nBOB_TOKEN={bt}\nCHANNEL_ID={channel}")


if __name__ == "__main__":
    main()
