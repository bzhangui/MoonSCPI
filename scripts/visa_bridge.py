"""Loopback VISA bridge. Explicit resource and query allowlists only."""
import argparse
import contextlib
import re
import socketserver
import threading

QUERY = re.compile(rb"(?:\*IDN|:?[a-zA-Z][a-zA-Z0-9_:]*)\?(?: \(@[123]\))?\n")


class Bridge(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, port, resources):
        self.resources = resources
        self.locks = {key: threading.Lock() for key in resources}
        super().__init__(("127.0.0.1", port), Handler)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(10)
        try:
            hello = self.rfile.readline(210).decode("ascii")
            resource = hello[5:-1]
            lock = self.server.locks.get(resource)
            if not hello.startswith("OPEN ") or not hello.endswith("\n") or not lock or not lock.acquire(timeout=.1):
                self.wfile.write(b"ERR\n")
                return
            try:
                with self.server.resources[resource]() as exchange:
                    self.wfile.write(b"OK\n")
                    while raw := self.rfile.readline(1024):
                        if not QUERY.fullmatch(raw):
                            break
                        reply = exchange(raw[:-1].decode("ascii"))
                        if not reply or len(reply) > 8388624:
                            break
                        self.wfile.write(reply)
            finally:
                lock.release()
        except (OSError, ValueError):
            return


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("resource")
    parser.add_argument("--allow", action="append", required=True)
    parser.add_argument("--port", type=int, default=5151)
    args = parser.parse_args()
    import pyvisa
    manager = pyvisa.ResourceManager()

    @contextlib.contextmanager
    def session():
        with contextlib.closing(manager.open_resource(args.resource)) as device:
            device.timeout = 3000

            def exchange(query):
                if query not in args.allow:
                    return None
                device.write_raw((query + "\n").encode("ascii"))
                return device.read_raw()
            yield exchange

    with Bridge(args.port, {args.resource: session}) as bridge:
        bridge.serve_forever()
