#!/usr/bin/env python3
"""A small stand-in for the Telegram Bot API, for tests/tgbot.sh.

    fake-telegram.py PORT TOKEN

Bot API:   /bot<TOKEN>/<method>  getMe, getUpdates, sendMessage, sendDocument,
           editMessageText, answerCallbackQuery, deleteWebhook, setMyCommands
Test API:  POST /test/message  {"from": ID, "text": "...", "chat_type": "private"}
           POST /test/callback {"from": ID, "data": "...", "message_id": N}
           GET  /test/sent     every message the bot sent (JSON list)
           POST /test/clear    forget sent messages
"""

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, TOKEN = int(sys.argv[1]), sys.argv[2]
lock = threading.Condition()
updates, sent = [], []
state = {"next_update": 1, "next_msg": 100}


def multipart(body, ctype):
    boundary = ctype.split("boundary=", 1)[1].encode()
    fields, files = {}, {}
    for part in body.split(b"--" + boundary):
        if b"\r\n\r\n" not in part:
            continue
        head, data = part.split(b"\r\n\r\n", 1)
        data = data[:-2] if data.endswith(b"\r\n") else data
        head = head.decode(errors="replace")
        name = head.split('name="', 1)[1].split('"', 1)[0]
        if 'filename="' in head:
            files[name] = (head.split('filename="', 1)[1].split('"', 1)[0], data.decode(errors="replace"))
        else:
            fields[name] = data.decode(errors="replace")
    return fields, files


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        ctype = self.headers.get("Content-Type", "")
        if ctype.startswith("multipart/form-data"):
            return multipart(raw, ctype)
        return (json.loads(raw.decode()) if raw else {}), {}

    def do_GET(self):
        if self.path == "/test/sent":
            with lock:
                return self.reply(200, sent)
        self.handle_bot()

    def do_POST(self):
        if self.path.startswith("/test/"):
            return self.handle_test()
        self.handle_bot()

    def handle_test(self):
        p, _ = self.body()
        with lock:
            if self.path == "/test/clear":
                sent.clear()
            elif self.path == "/test/message":
                uid = int(p["from"])
                chat = {"id": uid if p.get("chat_type", "private") == "private" else -100500,
                        "type": p.get("chat_type", "private")}
                updates.append({"update_id": state["next_update"], "message": {
                    "message_id": state["next_msg"], "date": int(time.time()), "chat": chat,
                    "from": {"id": uid, "is_bot": False, "first_name": p.get("name", "User"),
                             "username": p.get("username", "user%d" % uid)},
                    "text": p["text"]}})
                state["next_update"] += 1
                state["next_msg"] += 1
            elif self.path == "/test/callback":
                uid = int(p["from"])
                updates.append({"update_id": state["next_update"], "callback_query": {
                    "id": "cq%d" % state["next_update"], "from": {"id": uid, "is_bot": False, "first_name": "User"},
                    "message": {"message_id": int(p.get("message_id", 1)), "chat": {"id": uid, "type": "private"}},
                    "data": p["data"]}})
                state["next_update"] += 1
            lock.notify_all()
        self.reply(200, {"ok": True})

    def handle_bot(self):
        parts = self.path.split("?", 1)[0].split("/")
        if len(parts) != 3 or not parts[1].startswith("bot"):
            return self.reply(404, {"ok": False, "error_code": 404, "description": "Not Found"})
        if parts[1][3:] != TOKEN:
            return self.reply(401, {"ok": False, "error_code": 401, "description": "Unauthorized"})
        method = parts[2]
        p, files = self.body()
        if method == "getMe":
            return self.reply(200, {"ok": True, "result": {"id": 42, "is_bot": True, "first_name": "Test",
                                                           "username": "vpsp_test_bot"}})
        if method in ("deleteWebhook", "setMyCommands", "answerCallbackQuery"):
            return self.reply(200, {"ok": True, "result": True})
        if method == "getUpdates":
            offset = int(p.get("offset") or 0)
            deadline = time.time() + min(float(p.get("timeout") or 0), 2.0)
            with lock:
                while True:
                    updates[:] = [u for u in updates if u["update_id"] >= offset]
                    if updates or time.time() >= deadline:
                        break
                    lock.wait(max(0.0, deadline - time.time()))
                return self.reply(200, {"ok": True, "result": list(updates)})
        if method in ("sendMessage", "editMessageText", "sendDocument"):
            with lock:
                rec = {"method": method, "chat_id": int(p.get("chat_id")), "text": p.get("text", ""),
                       "caption": p.get("caption", ""), "reply_markup": p.get("reply_markup"),
                       "message_id": state["next_msg"]}
                if files:
                    rec["file_name"], rec["file"] = files["document"]
                sent.append(rec)
                state["next_msg"] += 1
            return self.reply(200, {"ok": True, "result": {"message_id": rec["message_id"]}})
        return self.reply(400, {"ok": False, "error_code": 400, "description": "unknown method " + method})


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
