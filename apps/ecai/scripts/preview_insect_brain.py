#!/usr/bin/env python3
"""Preview the packaged Insect Lab without an Erlang node (stdlib only)."""
import argparse
import functools
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=8765)
    args = parser.parse_args()
    static = Path(__file__).resolve().parents[1] / 'priv' / 'static'

    class Handler(SimpleHTTPRequestHandler):
        def do_GET(self):
            if self.path.split('?', 1)[0] in ('/', '/dashboard'):
                self.path = '/insect-brain.html'
            elif self.path.startswith('/static/'):
                self.path = self.path[len('/static'):]
            return super().do_GET()

    server = ThreadingHTTPServer(('127.0.0.1', args.port), functools.partial(Handler, directory=str(static)))
    print(f'ECAI Insect Lab: http://127.0.0.1:{args.port}/', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
