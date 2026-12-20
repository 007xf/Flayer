#!/usr/bin/env python3
"""Mac-only, offline native DNS-over-HTTPS proof, not a real provider check.
Creates and destroys a private TLS fixture. Only the test build's curl_easy_init is
wrapped to trust its temporary CA; normal certificate/hostname checks stay on.
No credentials or user preferences are read. Nothing is installed into the system trust store.
Run: /usr/bin/python3 scripts/tests/test_vod_policy_tls.py
"""
import ctypes as C
import http.server
import os
from pathlib import Path
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest


class Server(http.server.HTTPServer):
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "localhost"
        self.server_port = self.socket.getsockname()[1]


@unittest.skipUnless(sys.platform == "darwin", "requires the native macOS SDK and libcurl")
class NativeDoH(unittest.TestCase):
    def test_real_tls_bootstrap_hostname_wire_mime_and_refused_untrusted(self):
        root = Path(__file__).resolve().parents[2]
        src = root / "Sources/CVodPublicHTTP"
        payload = bytes.fromhex("000001000001000000000000") + b"\x07catalog\x07fixture\x04test\x00\x00\x01\x00\x01"
        expected = (b"\x00\x00\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00" + payload[12:]
                    + b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x01\x00\x04\x5e\x01\x02\x03")
        seen, names, proxy_requests, h2_payloads = [], [], [], []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def handle(self):
                if self.connection.selected_alpn_protocol() != "h2":
                    return super().handle()
                self.connection.settimeout(2)
                def send(kind,flags,stream,data=b""):
                    self.wfile.write(len(data).to_bytes(3,"big")+bytes([kind,flags])+stream.to_bytes(4,"big")+data)
                if self.rfile.read(24) != b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":
                    return
                send(4,0,0)  # empty server SETTINGS
                body=b""
                for _ in range(32):
                    frame=self.rfile.read(9)
                    if len(frame)!=9: return
                    n=int.from_bytes(frame[:3],"big")
                    if n>65535: return
                    typ,flags,stream=frame[3],frame[4],int.from_bytes(frame[5:9],"big")&0x7fffffff
                    chunk=self.rfile.read(n)
                    if typ==4 and not flags&1: send(4,1,0)
                    if typ==0 and stream==1:
                        if flags&8:
                            pad=chunk[0]; chunk=chunk[1:len(chunk)-pad]
                        body+=chunk
                    if stream==1 and typ in (0,1) and flags&1:
                        h2_payloads.append(body)
                        media=b"application/dns-message"
                        # HPACK static index 8 (:status 200), then literal content-type (name index 31).
                        send(1,4,1,b"\x88\x0f\x10"+bytes([len(media)])+media)
                        send(0,1,1,expected)
                        return

            def do_GET(self):
                proxy_requests.append((self.path,self.headers.get("User-Agent"),self.headers.get("Proxy-Authorization")))
                self.send_response(200); self.send_header("Content-Length","4"); self.end_headers(); self.wfile.write(b"okay")

            def do_POST(self):
                seen.append((self.path, self.headers["Content-Type"], self.headers["Accept"],
                             self.headers["User-Agent"], self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(200)
                self.send_header("Content-Type", "text/plain" if self.path == "/wrong-mime" else "application/dns-message")
                self.send_header("Content-Length", str(len(expected)))
                self.end_headers()
                self.wfile.write(expected)

        with tempfile.TemporaryDirectory(prefix="flayer-vod-native-tls-") as tmp:
            d = Path(tmp)
            def run(*args):
                subprocess.run(args, cwd=d, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                               check=True, timeout=60,
                               env={"PATH": "/usr/bin:/bin","HOME":str(d),"TMPDIR":str(d)})
            # The private keys are ephemeral, never logged or installed.
            (d/"ca.cnf").write_text("[req]\nprompt=no\ndistinguished_name=n\nx509_extensions=ca\n[n]\nCN=Disposable Flayer Fixture CA\n[ca]\nbasicConstraints=critical,CA:true\nkeyUsage=critical,keyCertSign,cRLSign\n")
            (d/"leaf.cnf").write_text("[leaf]\nbasicConstraints=CA:false\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:doh.flayer-fixture.test,IP:127.0.0.1\n")
            run("/usr/bin/openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","1","-config","ca.cnf","-out","ca.pem","-keyout","ca.key")
            run("/usr/bin/openssl","req","-new","-newkey","rsa:2048","-nodes","-subj","/CN=doh.flayer-fixture.test","-out","leaf.csr","-keyout","leaf.key")
            run("/usr/bin/openssl","x509","-req","-in","leaf.csr","-CA","ca.pem","-CAkey","ca.key","-CAcreateserial","-days","1","-extfile","leaf.cnf","-extensions","leaf","-out","leaf.pem")
            (d/"fixture.h").write_text(
                '#include <curl/curl.h>\nstatic const char *fixture_ca;\n'
                'void fixture_trust(const char *ca){fixture_ca=ca;}\n'
                'int fixture_h2(void){return !!(curl_version_info(CURLVERSION_NOW)->features&CURL_VERSION_HTTP2); }\n'
                'static CURL *test_init(void){CURL *h=curl_easy_init(); if(h && fixture_ca) '
                '{curl_easy_setopt(h,CURLOPT_CAINFO,fixture_ca); curl_easy_setopt(h,CURLOPT_PROXY_CAINFO,fixture_ca);} return h;}\n'
                '#define curl_easy_init() test_init()\n')
            run("/usr/bin/clang","-dynamiclib","-include",str(d/"fixture.h"),"-I",str(src/"include"),
                str(src/"VodPolicyHTTP.c"),"-lcurl","-o","fixture.dylib")
            lib = C.CDLL(str(d/"fixture.dylib"))
            lib.fixture_trust.argtypes = [C.c_char_p]
            lib.fv_policy_fetch.argtypes = [C.c_int] + [C.c_char_p]*5 + [C.c_uint16,C.c_void_p,C.c_size_t,C.c_long,C.c_size_t,C.c_void_p,C.c_void_p,C.POINTER(C.c_void_p),C.POINTER(C.c_size_t),C.POINTER(C.c_long)]
            libc = C.CDLL(None); libc.free.argtypes = [C.c_void_p]
            server = Server(("127.0.0.1",0),Handler)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(d/"leaf.pem",d/"leaf.key")
            ctx.set_servername_callback(lambda _, name, __: names.append(name))
            server.socket = ctx.wrap_socket(server.socket, server_side=True)
            thread = threading.Thread(target=server.serve_forever,daemon=True); thread.start()
            try:
                def fetch(path="/dns-query",host="doh.flayer-fixture.test"):
                    port = server.server_port
                    url = f"https://{host}:{port}{path}".encode("ascii")
                    result = C.c_void_p(); count=C.c_size_t(); status=C.c_long()
                    rc = lib.fv_policy_fetch(2,url,b"Flayer-DNS/1",b"",host.encode(),b"127.0.0.1",port,
                                             payload,len(payload),2000,65535,None,None,C.byref(result),C.byref(count),C.byref(status))
                    body = C.string_at(result,count.value) if result else b""
                    if result: libc.free(result)
                    return rc,status.value,body
                self.assertNotEqual(fetch()[0],0,"An untrusted disposable server must be rejected")
                self.assertEqual(len(seen),0)
                ca = os.fsencode(d/"ca.pem"); lib.fixture_trust(ca)
                self.assertEqual(fetch(),(0,200,expected))
                self.assertEqual(seen,[("/dns-query","application/dns-message","application/dns-message","Flayer-DNS/1",payload)])
                self.assertEqual(names[-1],"doh.flayer-fixture.test")
                self.assertNotEqual(fetch(host="not-in-cert.flayer-fixture.test")[0],0)
                self.assertEqual(len(seen),1)
                self.assertEqual(fetch("/wrong-mime")[0],7)
                port=server.server_port
                out=C.c_void_p(); n=C.c_size_t(); status=C.c_long()
                rc=lib.fv_policy_fetch(1,b"http://origin-without-dns.invalid/fixture",b"Only-This-Source",
                    f"https://127.0.0.1:{port}".encode(),b"127.0.0.1",b"127.0.0.1",port,None,0,2000,4096,None,None,
                    C.byref(out),C.byref(n),C.byref(status))
                try: self.assertEqual((rc,status.value,C.string_at(out,n.value) if out else b""),(0,200,b"okay"))
                finally:
                    if out: libc.free(out)
                self.assertEqual(proxy_requests,[("http://origin-without-dns.invalid/fixture","Only-This-Source",None)])
                if lib.fixture_h2():
                    ctx.set_alpn_protocols(["h2"])
                    self.assertEqual(fetch(),(0,200,expected))
                    self.assertEqual(h2_payloads,[payload],"real RFC 8484 POST over negotiated HTTP/2")
            finally:
                server.shutdown(); server.server_close(); thread.join(2)


if __name__=="__main__":
    unittest.main()
