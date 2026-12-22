"""A feed with one video episode, served whole or by range."""
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path
import argparse, json, time, os, hashlib
parser=argparse.ArgumentParser()
parser.add_argument('--port',type=int,required=True)
args=parser.parse_args()
media=Path(__file__).with_name('journey.mp4').read_bytes()
class Handler(BaseHTTPRequestHandler):
    def do_HEAD(self): self.respond(False)
    def do_GET(self): self.respond(True)
    def respond(self,body):
        if self.path.startswith('/feed.xml'):
            data=('''<?xml version="1.0"?><rss version="2.0" xmlns:psc="http://podlove.org/simple-chapters"><channel><title>Playback video fixture</title><link>https://example.invalid/video</link><description>Deterministic video</description><item><guid>video-journey</guid><title>Numbered two-track video</title><description>Original synthetic frame/tone fixture.</description><psc:chapters version="1.2"><psc:chapter start="00:00:00" title="Beginning"/><psc:chapter start="00:00:48" title="Midpoint"/></psc:chapters><enclosure url="http://127.0.0.1:%d/journey.mp4" type="video/mp4" length="%d"/></item></channel></rss>'''%(self.server.server_port,len(media))).encode()
            self.send_response(200); self.send_header('Content-Type','application/rss+xml'); self.send_header('Content-Length',str(len(data))); self.end_headers()
            if body:self.wfile.write(data)
            return
        payload=media
        if self.path != '/journey.mp4': self.send_error(404); return
        etag='\"'+hashlib.sha256(payload).hexdigest()+'\"'
        start,end=0,len(payload)-1; code=200
        if self.headers.get('Range') and self.headers.get('If-Range',etag) == etag:
            value=self.headers['Range'].removeprefix('bytes='); first,last=value.split('-',1)
            if not first:start=max(0,len(payload)-int(last))
            else:start=int(first);end=min(end,int(last)) if last else end
            if start>end or start>=len(payload):self.send_error(416);return
            code=206
        self.send_response(code); self.send_header('Content-Type','video/mp4'); self.send_header('Accept-Ranges','bytes'); self.send_header('ETag',etag)
        self.send_header('Content-Length',str(end-start+1))
        if code==206:self.send_header('Content-Range',f'bytes {start}-{end}/{len(payload)}')
        self.end_headers()
        print(json.dumps({'response':self.path,'status':code,'etag':etag,'entityBytes':len(payload),'start':start,'end':end,'ifRange':self.headers.get('If-Range')}),flush=True)
        if body:
            try:self.wfile.write(payload[start:end+1])
            except (BrokenPipeError,ConnectionResetError):pass
    def log_message(self,fmt,*values):print(json.dumps({'time':time.time(),'request':fmt%values,'range':self.headers.get('Range')}),flush=True)
server=ThreadingHTTPServer(('127.0.0.1',args.port),Handler)
print(json.dumps({'port':server.server_port,'pid':os.getpid(),'mediaBytes':len(media)}),flush=True)
try:server.serve_forever()
finally:server.server_close()
