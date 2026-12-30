"""A stand-in for the server on a home network, for the check in the simulator: plain http and ws by address.

It signs in whoever asks, sends one message and rings once, and writes down what the app says. python3 lan_server.py <port> <log>
"""
import base64, hashlib, json, struct, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ME, OTHER = "+14155550100", "+14155550101"
LOG = open(sys.argv[2], "a", buffering=1)
ANSWERS = {
    "GET /health": {"ok": True, "version": "check", "attestation": True},
    "GET /verify/methods": {"methods": ["detect", "sms"]},
    "POST /verify/start": {"verifyId": "v1", "expiresIn": 600, "channel": "sms", "devCode": "123456"},
    "POST /verify/check": {"token": "t1", "number": ME, "deviceId": "d", "otherDevices": []},
    "GET /me": {"number": ME, "name": "Me", "state": "proven", "devices": []},
    "GET /me/links": {"events": []},
    "GET /groups": {"groups": []},
    "GET /turn": {"iceServers": [], "ttl": 60},
    "POST /me/blocks": {"numbers": []},
    "POST /contacts/lookup": {"registered": [{"number": OTHER, "name": "Ada"}]},
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == "/api/v1/ws":
            return self.socket()
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        what = f"{self.command} {self.path.split('?')[0].removeprefix('/api/v1')}"
        print(what, file=LOG)
        answer = ANSWERS.get(what, {"ok": True})
        body = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_PUT = do_DELETE = do_GET

    def say(self, frame):
        data = json.dumps(frame).encode()
        head = bytes([0x81, len(data)]) if len(data) < 126 else bytes([0x81, 126]) + struct.pack(">H", len(data))
        self.wfile.write(head + data)
        self.wfile.flush()

    def socket(self):
        print("socket", self.headers.get("Authorization"), file=LOG)
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True
        threading.Thread(target=self.tell, daemon=True).start()
        while True:
            head = self.rfile.read(2)
            if len(head) < 2 or head[0] & 15 == 8:
                return
            size = head[1] & 127
            if size == 126:
                size = struct.unpack(">H", self.rfile.read(2))[0]
            elif size == 127:
                size = struct.unpack(">Q", self.rfile.read(8))[0]
            mask = self.rfile.read(4)
            text = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(size))).decode()
            print("app:", text, file=LOG)
            frame = json.loads(text)
            if frame["t"] == "ping":
                self.say({"t": "pong"})
            elif "rid" in frame:
                self.say({"t": "ok", "rid": frame["rid"], "ts": int(time.time() * 1000)})

    def tell(self):
        now = int(time.time() * 1000)
        try:
            self.say({"t": "ev", "seq": 1, "ev": {"k": "msg", "id": "m1", "conv": f"d:{ME},{OTHER}", "from": OTHER, "ts": now, "text": "hello over plain http"}})
            self.say({"t": "ready"})
            time.sleep(12)
            self.say({"t": "call.invite", "callId": "0b5a3f0e-6a55-4b0e-9f7e-3c1d2e4f5a6b", "from": OTHER, "fromDevice": "x", "video": True, "ts": now})
            time.sleep(12)
            self.say({"t": "call.end", "callId": "0b5a3f0e-6a55-4b0e-9f7e-3c1d2e4f5a6b", "reason": "cancelled"})
        except OSError:
            pass


ThreadingHTTPServer(("0.0.0.0", int(sys.argv[1])), Handler).serve_forever()
