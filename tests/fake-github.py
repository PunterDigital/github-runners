"""A stand-in for the few GitHub calls the manager makes. Used by tests/manager.sh only."""
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

runners = {}  # id -> time of the last beat
state = {"refuse": 0, "jobs": {}, "signups": []}


class Handler(BaseHTTPRequestHandler):
    def answer(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        part = self.path.strip("/").split("/")
        if part[0] == "beat":  # the fake runner: "still here", gets its job if there is one
            runners[part[1]] = time.time()
            self.answer(200, {"job": state["jobs"].pop(part[1], "")})
        elif part[0] == "test":  # the test script
            if part[1] == "refuse":
                state["refuse"] = int(part[2])
            elif part[1] == "job":
                state["jobs"][part[2]] = part[3]
            self.answer(200, state)
        elif self.headers.get("Authorization") != "Bearer secret-token":
            self.answer(401, {"message": "no token"})
        elif part[-1] not in runners:
            self.answer(404, {"message": "Not Found"})
        else:
            seen = time.time() - runners[part[-1]] < 8
            self.answer(200, {"id": int(part[-1]), "status": "online" if seen else "offline"})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        state["signups"].append(round(time.time(), 1))
        if state["refuse"] > 0:
            state["refuse"] -= 1
            return self.answer(503, {"message": "try later"})
        number = str(len(state["signups"]))
        runners[number] = 0
        self.answer(201, {"runner": {"id": int(number), "name": body["name"]}, "encoded_jit_config": number})

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 80), Handler).serve_forever()
