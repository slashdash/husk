import http.server, socketserver, sys

root = sys.argv[1]
portfile = sys.argv[2]

class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

srv = S(('127.0.0.1', 0), lambda *a, **kw: H(*a, directory=root, **kw))
with open(portfile, 'w') as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
