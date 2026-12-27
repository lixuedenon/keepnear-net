# p2p/android-trial/peer.py
"""The "PC": keepnear-p2p (argument) with an echo behind it. Its address is
written to peer.txt."""
import json, socket, subprocess, sys, threading

srv = socket.create_server(("127.0.0.1", 0))


def one(s):
    f = s.makefile("rb")
    print("in:", f.readline().decode().strip(), flush=True)
    while b := f.read1(65536):
        s.sendall(b)


def serve():
    while True:
        s, _ = srv.accept()
        threading.Thread(target=one, args=(s,), daemon=True).start()


threading.Thread(target=serve, daemon=True).start()
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
p.stdin.write(json.dumps({"id": 1, "op": "start", "to": srv.getsockname()[1]}) + "\n")
p.stdin.flush()
for line in p.stdout:
    j = json.loads(line)
    if j.get("id") == 1:
        open("peer.txt", "w").write(j["me"])
        print("online", j["online"], flush=True)
