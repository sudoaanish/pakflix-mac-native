#!/usr/bin/env python3
"""Two loopback origins; output only ports and redacted counters. Controlled by stdin."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json, threading, urllib.parse, sys
lock=threading.Lock();counts={};hold_seen=threading.Event();release=threading.Event()
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args):pass
    def do_GET(self):self.handle_request()
    def do_POST(self):self.handle_request()
    def handle_request(self):
        path=urllib.parse.urlsplit(self.path).path;side='sink' if self.server is sink else 'source'
        with lock:
            key=side+path;entry=counts.setdefault(key,{'requests':0,'authorization':False,'custom_token':False,'query_token':False,'password_body':False})
            entry['requests']+=1
            entry['authorization']|=bool(self.headers.get('Authorization'))
            entry['custom_token']|=bool(self.headers.get('X-Emby-Token'))
            entry['query_token']|=any(k.lower() in ['api_key','apikey','token'] for k,_ in urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
            if self.headers.get('Content-Length'):
                body=self.rfile.read(int(self.headers['Content-Length']));entry['password_body']|=b'Pw' in body
        target=None
        if path=='/redirect/same':target='/final'
        elif path=='/redirect/cross':target='http://127.0.0.1:%d/final?api_key=security-synthetic-token'%sink.server_port
        elif path=='/redirect/loop':target=path
        elif path.startswith('/redirect/chain/'):
            i=int(path.rsplit('/',1)[1]);target='/final' if i==2 else '/redirect/chain/%d'%(i+1)
        elif path.startswith('/redirect/many/'):
            target='/redirect/many/%d'%(int(path.rsplit('/',1)[1])+1)
        elif path=='/hold':
            hold_seen.set();release.wait(5);target='http://127.0.0.1:%d/final?api_key=security-synthetic-token'%sink.server_port
        if target:
            self.send_response(307 if self.command=='POST' else 302);self.send_header('Location',target);self.send_header('Content-Length','0');self.end_headers();return
        data=b'fixture';self.send_response(200);self.send_header('Content-Length',str(len(data)));self.end_headers()
        try:self.wfile.write(data)
        except (BrokenPipeError,ConnectionResetError):pass
source=ThreadingHTTPServer(('127.0.0.1',0),Handler);sink=ThreadingHTTPServer(('127.0.0.1',0),Handler)
for server in (source,sink):threading.Thread(target=server.serve_forever,daemon=True).start()
print(json.dumps({'source':source.server_port,'sink':sink.server_port}),flush=True)
try:
    for command in sys.stdin:
        command=command.strip()
        if command=='stats':
            with lock:result=dict(counts)
        elif command=='await-hold':result={'arrived':hold_seen.wait(5)}
        elif command=='release':release.set();result={'released':True}
        elif command=='quit':break
        else:result={'invalid':True}
        print(json.dumps(result),flush=True)
finally:
    release.set();source.shutdown();sink.shutdown();source.server_close();sink.server_close()
