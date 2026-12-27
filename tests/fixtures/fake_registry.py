import http.server, socketserver, hashlib, os, sys, tempfile, uuid, urllib.parse, threading
root = sys.argv[1]
portfile = sys.argv[2] if len(sys.argv) > 2 else ''
os.makedirs(root, exist_ok=True)
packages = {}
lock = threading.Lock()

def blob_path(repo, digest):
    d = os.path.join(root, repo.replace('/', '_'), 'blobs')
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, digest.replace(':', '_'))

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def do_log(self): pass
    def send(self, code, headers=None, body=b''):
        self.send_response(code)
        headers = headers or {}
        headers.setdefault('Content-Length', str(len(body)))
        for k, v in headers.items(): self.send_header(k, v)
        self.end_headers()
        if body and self.command != 'HEAD': self.wfile.write(body)
    def store_blob(self, repo, digest, path):
        h = hashlib.sha256()
        with open(path, 'rb') as f:
            for c in iter(lambda: f.read(65536), b''): h.update(c)
        if 'sha256:' + h.hexdigest() != digest: return False
        os.replace(path, blob_path(repo, digest))
        return True
    def do_HEAD(self):
        self.do_log()
        p = urllib.parse.urlparse(self.path).path
        parts = p.strip('/').split('/')
        if len(parts) >= 5 and parts[0] == 'v2' and parts[-2] == 'blobs':
            repo = '/'.join(parts[1:-2]); digest = parts[-1]
            bp = blob_path(repo, digest)
            if os.path.exists(bp):
                self.send(200, {'Docker-Content-Digest': digest, 'Content-Length': str(os.path.getsize(bp))})
            else: self.send(404)
        else: self.send(404)
    def do_POST(self):
        self.do_log()
        p = urllib.parse.urlparse(self.path).path
        if p.endswith('/blobs/uploads/'):
            repo = '/'.join(p.strip('/').split('/')[1:-2])
            uid = uuid.uuid4().hex
            path = os.path.join(root, 'up-' + uid)
            open(path, 'wb').close()
            packages[uid] = (repo, path)
            self.send(202, {'Location': f'/v2/{repo}/blobs/uploads/{uid}', 'Range': '0-0'})
        else: self.send(404)
    def do_PATCH(self):
        self.do_log()
        u = urllib.parse.urlparse(self.path)
        parts = u.path.strip('/').split('/')
        uid = parts[-1]
        if uid not in packages: return self.send(404)
        repo, path = packages[uid]
        n = int(self.headers.get('Content-Length', '0'))
        body = self.rfile.read(n)
        cr = self.headers.get('Content-Range', '')
        cur = os.path.getsize(path)
        if cr:
            a, b = cr.split('-')
            if int(a) != cur or int(b) != cur + len(body) - 1:
                return self.send(416)
        with open(path, 'ab') as f: f.write(body)
        self.send(202, {'Location': f'/v2/{repo}/blobs/uploads/{uid}', 'Range': f'0-{os.path.getsize(path)-1}'})
    def do_PUT(self):
        self.do_log()
        u = urllib.parse.urlparse(self.path)
        parts = u.path.strip('/').split('/')
        if len(parts) >= 4 and parts[-2] == 'manifests':
            tag = parts[-1]; repo = '/'.join(parts[1:-2])
            n = int(self.headers.get('Content-Length', '0'))
            body = self.rfile.read(n)
            h = 'sha256:' + hashlib.sha256(body).hexdigest()
            d = os.path.join(root, repo.replace('/', '_'), 'manifests'); os.makedirs(d, exist_ok=True)
            open(os.path.join(d, tag), 'wb').write(body)
            return self.send(201, {'Docker-Content-Digest': h})
        uid = parts[-1]
        if uid not in packages: return self.send(404)
        repo, path = packages.pop(uid)
        q = urllib.parse.parse_qs(u.query)
        digest = q.get('digest', [''])[0]
        n = int(self.headers.get('Content-Length', '0'))
        if n:
            with open(path, 'ab') as f: f.write(self.rfile.read(n))
        if not digest or not self.store_blob(repo, digest, path):
            return self.send(400)
        # Omit Docker-Content-Digest to force ranged confirm GET path.
        self.send(201)
    def do_GET(self):
        self.do_log()
        p = urllib.parse.urlparse(self.path).path
        parts = p.strip('/').split('/')
        if len(parts) >= 5 and parts[0] == 'v2' and parts[-2] == 'blobs':
            repo = '/'.join(parts[1:-2]); digest = parts[-1]
            bp = blob_path(repo, digest)
            if not os.path.exists(bp): return self.send(404)
            data = open(bp, 'rb').read()
            rng = self.headers.get('Range')
            if rng:
                a, b = rng.replace('bytes=', '').split('-')
                a, b = int(a), min(int(b), len(data)-1)
                return self.send(206, {'Content-Range': f'bytes {a}-{b}/{len(data)}', 'Docker-Content-Digest': digest}, data[a:b+1])
            return self.send(200, {'Docker-Content-Digest': digest}, data)
        if len(parts) >= 4 and parts[-2] == 'manifests':
            tag = parts[-1]; repo = '/'.join(parts[1:-2])
            mp = os.path.join(root, repo.replace('/', '_'), 'manifests', tag)
            if not os.path.exists(mp): return self.send(404)
            data = open(mp, 'rb').read()
            return self.send(200, {'Docker-Content-Digest': 'sha256:' + hashlib.sha256(data).hexdigest()}, data)
        self.send(404)

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
port = int(sys.argv[3]) if len(sys.argv) > 3 else 0
srv = S(('127.0.0.1', port), H)
if portfile:
    open(portfile, 'w').write(str(srv.server_address[1]))
srv.serve_forever()
