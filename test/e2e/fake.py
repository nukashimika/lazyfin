# A stand-in Jellyfin server: one film, one episode, direct play. Args: fixtures media logfile
import json, os, re, sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

fx, srv, log = sys.argv[1], sys.argv[2], open(sys.argv[3], 'a', buffering=1)
def load(name, root=fx):
    with open(os.path.join(root, name), 'rb') as f:
        return f.read()

ep = json.loads(load('items.json'))['Items'][0]
movie = {"Id": "4" * 32, "Name": "Test Film", "Type": "Movie", "ProductionYear": 2026, "RunTimeTicks": 3000000000,
         "UserData": {"PlaybackPositionTicks": 300000000, "Played": False, "IsFavorite": False, "PlayCount": 0, "Key": "k", "ItemId": "4"},
         "ImageTags": {"Primary": "t"}}
ep['ImageTags'] = {'Primary': 't'}
if os.environ.get('E2E_CHAPTERS'):  # "name@seconds,..."
    movie['Chapters'] = [{"Name": n, "StartPositionTicks": int(t) * 10**7}
                         for n, t in (c.split('@') for c in os.environ['E2E_CHAPTERS'].split(','))]
info = json.loads(load('playbackinfo.json'))
for m in info['MediaSources']:
    m['MediaStreams'] = [
        {"Type": "Video", "Index": 0, "IsExternal": False},
        {"Type": "Audio", "Index": 1, "Language": "eng", "DisplayTitle": "English", "IsExternal": False},
        {"Type": "Subtitle", "Index": 2, "Language": "eng", "DisplayTitle": "English", "IsExternal": True,
         "DeliveryMethod": "External", "IsExternalUrl": False, "DeliveryUrl": "/Videos/x/src1/Subtitles/2/0/Stream.srt"}]
    m['DefaultSubtitleStreamIndex'] = 2
    if os.environ.get('E2E_SECOND_AUDIO'):
        m['MediaStreams'].insert(2, {"Type": "Audio", "Index": 3, "Language": "jpn", "DisplayTitle": "Japanese", "IsExternal": False})

class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def reply(self, code, body=b''):
        self.send_response(code)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def video(self):
        path = os.environ.get('E2E_VIDEO') or os.path.join(srv, 'video.mkv')
        size = os.path.getsize(path)
        m = re.match(r'bytes=(\d+)-(\d*)', self.headers.get('Range') or '')
        a = int(m[1]) if m else 0
        b = int(m[2]) if m and m[2] else size - 1
        self.send_response(206 if m else 200)
        self.send_header('Content-Length', str(b - a + 1))
        self.send_header('Accept-Ranges', 'bytes')
        if m:
            self.send_header('Content-Range', f'bytes {a}-{b}/{size}')
        self.end_headers()
        try:
            with open(path, 'rb') as f:
                f.seek(a)
                left = b - a + 1
                while left > 0:
                    chunk = f.read(min(left, 1 << 16))
                    left -= len(chunk)
                    self.wfile.write(chunk)
        except OSError:
            self.close_connection = True

    def go(self):
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        p = self.path.split('?')[0]
        if '/Sessions/Playing' in p:
            j = json.loads(body)
            log.write(f"{p} ticks={j.get('PositionTicks')} paused={j.get('IsPaused')}\n")
        if 'Subtitles' in p:
            return self.reply(200, load('sub.srt', srv))
        # E2E_EXPIRE=info|stream: the session ends when that is first asked for.
        where = os.environ.get('E2E_EXPIRE')
        if where and (p.endswith('/PlaybackInfo') if where == 'info' else p.startswith('/Videos/') and 'Subtitles' not in p):
            self.server.expired = True
        if getattr(self.server, 'expired', False) and not p.startswith(('/System/', '/Users/Authenticate')):
            log.write(f"401 {p}\n")
            return self.reply(401)
        if '/Images/' in p:
            return self.reply(200, load('poster.png', srv))
        if p.startswith('/Videos/'):
            return self.video()
        table = {'/System/Info/Public': b'{"Version":"10.11.0","ServerName":"fake","Id":"f"}',
                 '/Users/Me': load('user.json'), '/UserViews': load('userviews.json'),
                 '/UserItems/Resume': json.dumps({'Items': [movie, ep], 'TotalRecordCount': 2}).encode(),
                 '/Items/Latest': b'[]'}
        if p.startswith('/Users/Authenticate'):
            self.server.expired = False
            return self.reply(200, load('authentication.json'))
        if p in table:
            return self.reply(200, table[p])
        if p.endswith('/PlaybackInfo'):
            return self.reply(200, json.dumps(info).encode())
        if p.endswith(('LocalTrailers', 'SpecialFeatures')):
            return self.reply(200, b'[]')
        if p == '/Items/' + movie['Id']:
            return self.reply(200, json.dumps(movie).encode())
        if re.fullmatch(r'/Items/\w+', p):
            return self.reply(200, json.dumps(ep).encode())
        if self.command != 'GET':
            return self.reply(204)
        return self.reply(200, b'{"Items":[],"TotalRecordCount":0}')

    do_GET = do_POST = do_DELETE = go

ThreadingHTTPServer(('127.0.0.1', 18096), H).serve_forever()
