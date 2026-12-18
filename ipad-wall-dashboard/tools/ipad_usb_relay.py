#!/usr/bin/env python3
"""USB relay to the iPad: localhost:2222 -> the iPad's port 22, through usbmuxd (same as iproxy).

Usage: python3 ipad_usb_relay.py [port_local] [port_ipad]
Then:  ssh -p 2222 root@localhost
"""
import plistlib, socket, struct, sys, threading

LOCAL_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 2222
DEVICE_PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 22
IPAD_UDID_PREFIX = ""   # start of the iPad's UDID, to pick it when several devices are plugged in ("" = the first one)


def mux_request(sock, payload, tag=1):
    body = plistlib.dumps(payload)
    sock.sendall(struct.pack("<IIII", 16 + len(body), 1, 8, tag) + body)
    hdr = sock.recv(16)
    ln = struct.unpack("<IIII", hdr)[0]
    data = b""
    while len(data) < ln - 16:
        data += sock.recv(ln - 16 - len(data))
    return plistlib.loads(data)


def base():
    return {"ClientVersionString": "ipad-relay", "ProgName": "ipad-relay", "kLibUSBMuxVersion": 3}


def ipad_device_id():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect("/var/run/usbmuxd")
    r = mux_request(s, dict(base(), MessageType="ListDevices"))
    s.close()
    for d in r.get("DeviceList", []):
        p = d["Properties"]
        if p.get("ConnectionType") == "USB" and p["SerialNumber"].startswith(IPAD_UDID_PREFIX):
            return p["DeviceID"]
    return None


def open_device_port(port):
    did = ipad_device_id()
    if did is None:
        raise RuntimeError("iPad not plugged in over USB")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect("/var/run/usbmuxd")
    r = mux_request(s, dict(base(), MessageType="Connect", DeviceID=did, PortNumber=socket.htons(port)))
    if r.get("Number") != 0:
        s.close()
        raise RuntimeError("port %d closed on the iPad (code %s)" % (port, r.get("Number")))
    return s


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(client):
    try:
        dev = open_device_port(DEVICE_PORT)
    except RuntimeError as e:
        print("refused:", e, flush=True)
        client.close()
        return
    threading.Thread(target=pump, args=(client, dev), daemon=True).start()
    threading.Thread(target=pump, args=(dev, client), daemon=True).start()


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", LOCAL_PORT))
srv.listen(5)
print("USB relay ready: localhost:%d -> iPad:%d  (Ctrl-C to stop)" % (LOCAL_PORT, DEVICE_PORT), flush=True)
try:
    while True:
        c, _ = srv.accept()
        handle(c)
except KeyboardInterrupt:
    pass
