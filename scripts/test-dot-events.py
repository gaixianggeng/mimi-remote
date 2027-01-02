#!/usr/bin/env python3
"""Local #1548 experiment. A single synthetic owner, no real accounts or callbacks."""

import base64
import datetime
import hashlib
import hmac
import http.client
import http.server
import json
import secrets
import sys
import threading
import time
import unittest


def shape(*fields):
    return {"type": "object", "properties": {key: {"type": "string"} for key in fields},
            "required": list(fields), "additionalProperties": False}


EVENT = {"name": "message.created", "description": "New owner message in the test DM",
         "delivery": ["webhook"], "inputSchema": shape("channel_id"),
         "payloadSchema": shape("message_id")}
TOOLS = [
    {"name": "read_message", "description": "Read an original test message by reference.",
     "inputSchema": shape("message_id"), "annotations": {"readOnlyHint": True}},
    {"name": "reply", "description": "Reply once to the referenced message in its original DM.",
     "inputSchema": shape("message_id", "text"), "annotations": {"readOnlyHint": False}},
]
FILTER = {"name": EVENT["name"], "arguments": {"channel_id": "fixture"}}


def utc(seconds):
    return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).isoformat()


class Inbox:
    """Bound to the owner of the test pipe. Never select an owner from message text."""

    def __init__(self, receiver=None):
        self.receiver = receiver
        self.messages = {}
        self.replies = {}
        self.subscription = None
        self.expires = 0

    def post(self, channel, author, text):
        if time.time() >= self.expires or channel != "fixture" or author != "owner":
            return None
        ref = secrets.token_hex(12)
        self.messages[ref] = text
        event = {"name": EVENT["name"], "timestamp": utc(time.time()), "cursor": None,
                 "eventId": secrets.token_hex(12), "data": {"message_id": ref}}
        self.send(event)
        return event

    def send(self, event):
        if time.time() >= self.expires:
            raise ValueError
        body = json.dumps(event, separators=(",", ":")).encode()
        mid = event.get("eventId") or secrets.token_hex(12)
        stamp = str(int(time.time()))
        signed = mid.encode() + b"." + stamp.encode() + b"." + body
        mac = hmac.digest(self.key, signed, "sha256")
        headers = {"webhook-id": mid, "webhook-timestamp": stamp,
                   "webhook-signature": "v1," + base64.b64encode(mac).decode(),
                   "Content-Type": "application/json", "X-MCP-Subscription-Id": self.subscription}
        # A test-only loopback listener. Never connect to a destination supplied by RPC.
        conn = http.client.HTTPConnection("127.0.0.1", self.receiver.server_port, timeout=3)
        try:
            conn.request("POST", "/fixture", body, headers)
            response = conn.getresponse()
            if not 200 <= response.status < 300:
                raise ValueError
            return json.loads(response.read() or b"{}")
        finally:
            conn.close()

    def revoke(self):
        self.expires = 0
        self.subscription = None
        self.key = None
        self.messages.clear()
        self.replies.clear()

    def subscribe(self, method, params):
        delivery = params["delivery"]
        if (not self.receiver or params["name"] != EVENT["name"]
                or params["arguments"] != FILTER["arguments"]
                or delivery["mode"] != "webhook" or delivery["url"] != self.receiver.url):
            raise ValueError
        if method == "events/unsubscribe":
            self.revoke()
            return {}
        prefix, _, encoded = delivery["secret"].partition("_")
        key = base64.b64decode(encoded, validate=True)
        if prefix != "whsec" or not 24 <= len(key) <= 64:
            raise ValueError
        if self.subscription and self.expires > time.time() and self.key == key:
            return self.info()
        self.revoke()
        self.key = key
        self.subscription = secrets.token_hex(12)
        self.expires = time.time() + 60
        challenge = secrets.token_hex(24)
        try:
            result = self.send({"type": "verification", "challenge": challenge})
            if not hmac.compare_digest(result["challenge"], challenge):
                raise ValueError
        except (KeyError, ValueError, OSError):
            self.revoke()
            raise ValueError
        return self.info()

    def info(self):
        return {"id": self.subscription, "refreshBefore": utc(self.expires),
                "cursor": None, "truncated": False}

    def tool(self, name, args):
        ref = args["message_id"]
        if ref not in self.messages or time.time() >= self.expires:
            raise ValueError
        if name == "read_message" and set(args) == {"message_id"}:
            return self.messages[ref]
        if name != "reply" or set(args) != {"message_id", "text"}:
            raise ValueError
        text = args["text"]
        if not isinstance(text, str) or not 0 < len(text.strip()) <= 512:
            raise ValueError
        if self.replies.setdefault(ref, text) != text:
            raise ValueError
        return "recorded"

    def call(self, method, params):
        if method == "initialize":
            capabilities = {"tools": {}}
            if self.receiver:
                capabilities["events"] = {}
            return {"protocolVersion": params["protocolVersion"], "capabilities": capabilities,
                    "serverInfo": {"name": "mimi-dot-fixture", "version": "0.1"}}
        if method == "tools/list":
            return {"tools": TOOLS}
        if method == "events/list" and self.receiver:
            return {"events": [EVENT]}
        if method in ("events/subscribe", "events/unsubscribe"):
            return self.subscribe(method, params)
        if method == "tools/call":
            text = self.tool(params["name"], params["arguments"])
            return {"content": [{"type": "text", "text": text}]}
        raise ValueError


def serve_fixture():
    """Allow an actual MCP client to test the tools with one preloaded synthetic message."""
    box = Inbox()
    box.messages["sample"] = "blue"
    box.expires = time.time() + 120
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        response = {"jsonrpc": "2.0", "id": request["id"]}
        method = request["method"]
        try:
            response["result"] = box.call(method, request.get("params", {}))
        except (KeyError, TypeError, ValueError):
            if method == "tools/call":
                response["result"] = {"isError": True,
                                      "content": [{"type": "text", "text": "rejected"}]}
            else:
                response["error"] = {"code": -32601, "message": "Not available in fixture"}
        print(json.dumps(response), flush=True)


class Callback(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        mid = self.headers["webhook-id"]
        stamp = self.headers["webhook-timestamp"]
        check = hmac.new(self.server.key, digestmod=hashlib.sha256)
        check.update(f"{mid}.{stamp}.".encode())
        check.update(body)
        signature = "v1," + base64.b64encode(check.digest()).decode()
        if not hmac.compare_digest(signature, self.headers["webhook-signature"]):
            self.send_error(403)
            return
        data = json.loads(body)
        if data.get("type") == "verification":
            self.server.verified = self.headers["X-MCP-Subscription-Id"]
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"challenge": data["challenge"]}).encode())
            return
        if mid != data["eventId"] or self.headers["X-MCP-Subscription-Id"] != self.server.verified:
            self.send_error(400)
            return
        self.server.events.setdefault(mid, data)
        self.send_response(202)
        self.end_headers()


class DotEvents(unittest.TestCase):
    def setUp(self):
        receiver = http.server.HTTPServer(("127.0.0.1", 0), Callback)
        self.addCleanup(receiver.server_close)
        receiver.key = secrets.token_bytes(32)
        receiver.url = f"http://127.0.0.1:{receiver.server_port}/fixture"
        receiver.events = {}
        thread = threading.Thread(target=receiver.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(receiver.shutdown)
        self.box = Inbox(receiver)
        self.delivery = {"url": receiver.url, "mode": "webhook"}
        self.params = dict(FILTER, delivery=dict(self.delivery, secret="whsec_" +
                                               base64.b64encode(receiver.key).decode()))
        self.sub = self.box.call("events/subscribe", self.params)
        self.assertEqual(self.sub["id"], receiver.verified)

    def test_receipt_does_not_reply_and_retries_do_not_duplicate(self):
        self.assertEqual(self.box.call("events/subscribe", self.params), self.sub)
        first = self.box.post("fixture", "owner", "blue")
        self.box.send(first)
        self.box.post("fixture", "owner", "green")
        self.assertEqual(self.box.replies, {})
        events = list(self.box.receiver.events.values())
        self.assertEqual(len(events), 2)
        for event, expected in zip(reversed(events), ["green", "blue"]):
            args = event["data"]
            self.assertEqual(set(args), {"message_id"})
            self.assertEqual(self.box.tool("read_message", args), expected)
            for _ in range(2):
                self.box.tool("reply", dict(args, text=expected))
            with self.assertRaises(ValueError):
                self.box.tool("reply", dict(args, text="conflict"))
        self.assertEqual(self.box.replies, self.box.messages)
        self.assertEqual(len(self.box.receiver.events), 2)

    def test_filter_isolation_and_revocation(self):
        self.assertIsNone(self.box.post("other", "owner", "ignore"))
        self.assertIsNone(self.box.post("fixture", "dot", "ignore"))
        args = self.box.post("fixture", "owner", "blue")["data"]
        with self.assertRaises(ValueError):
            self.box.tool("reply", dict(args, text="x", channel_id="other"))
        with self.assertRaises(ValueError):
            self.box.tool("reply", dict(message_id="other", text="x"))
        for _ in range(2):
            self.box.call("events/unsubscribe", dict(FILTER, delivery=self.delivery))
        self.assertIsNone(self.box.post("fixture", "owner", "late"))
        with self.assertRaises(ValueError):
            self.box.tool("reply", dict(args, text="late"))
        self.assertEqual(len(self.box.receiver.events), 1)

    def test_expired_references_do_not_survive_resubscription(self):
        args = self.box.post("fixture", "owner", "blue")["data"]
        self.box.tool("reply", dict(args, text="ok"))
        self.box.expires = time.time() - 1
        new = self.box.call("events/subscribe", self.params)
        self.assertNotEqual(new["id"], self.sub["id"])
        self.assertEqual(self.box.replies, {})
        with self.assertRaises(ValueError):
            self.box.tool("read_message", args)
        with self.assertRaises(ValueError):
            self.box.tool("reply", dict(args, text="late"))

    def test_discovery_only_advertises_available_capabilities(self):
        params = {"protocolVersion": "2025-11-25"}
        self.assertIn("events", self.box.call("initialize", params)["capabilities"])
        self.assertEqual(self.box.call("events/list", {})["events"], [EVENT])
        tools_only = Inbox()
        self.assertNotIn("events", tools_only.call("initialize", params)["capabilities"])
        with self.assertRaises(ValueError):
            tools_only.call("events/list", {})

    def test_callback_mismatch_signature_and_expiry(self):
        with self.assertRaises(ValueError):
            self.box.call("events/subscribe", dict(FILTER, delivery=dict(self.delivery, url="other")))
        self.box.receiver.key = secrets.token_bytes(32)
        with self.assertRaises(ValueError):
            self.box.post("fixture", "owner", "bad signature")
        self.box.expires = time.time() - 1
        self.assertIsNone(self.box.post("fixture", "owner", "expired"))
        self.assertEqual(self.box.receiver.events, {})


if __name__ == "__main__":
    if sys.argv[1:] == ["--stdio-fixture"]:
        serve_fixture()
    else:
        unittest.main()
