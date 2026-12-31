# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Copyright (c) 2026 The bare-swift Project Authors.
"""A TLS 1.3 HTTP/1.1 server for the client's TLS tests.

Usage: python3 server.py CERT KEY
Prints the port it listens on (127.0.0.1, kernel-assigned), then serves
until killed, one thread per connection. Paths:

  /hello          200 "hello", Content-Length, keep-alive
  /count          200 with the number of requests seen on this connection
  /echo           200 with the request body
  /close          200 "closing", no length: body ends with close_notify
  /truncate       200 "cut", no length: TCP close without close_notify
  /redirect?to=U  302 to U
"""
import socket
import ssl
import sys
import threading
from urllib.parse import parse_qs, urlsplit

cert, key = sys.argv[1], sys.argv[2]
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.minimum_version = ssl.TLSVersion.TLSv1_3
context.load_cert_chain(cert, key)
context.set_alpn_protocols(["http/1.1"])

listener = socket.socket()
listener.bind(("127.0.0.1", 0))
listener.listen(64)
print(listener.getsockname()[1], flush=True)


def reply(conn, status, body, headers=()):
    head = [f"HTTP/1.1 {status}"] + list(headers)
    conn.sendall(("\r\n".join(head) + "\r\n\r\n").encode() + body)


def serve(raw):
    try:
        conn = context.wrap_socket(raw, server_side=True)
    except (ssl.SSLError, OSError):
        raw.close()
        return
    data = b""
    count = 0
    try:
        while True:
            while b"\r\n\r\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    conn.close()
                    return
                data += chunk
            head, data = data.split(b"\r\n\r\n", 1)
            lines = head.decode("latin-1").split("\r\n")
            target = lines[0].split(" ")[1]
            length = 0
            for line in lines[1:]:
                name, _, value = line.partition(":")
                if name.strip().lower() == "content-length":
                    length = int(value.strip())
            while len(data) < length:
                data += conn.recv(65536)
            body, data = data[:length], data[length:]
            count += 1
            url = urlsplit(target)
            if url.path == "/hello":
                reply(conn, "200 OK", b"hello", ["Content-Length: 5"])
            elif url.path == "/count":
                text = str(count).encode()
                reply(conn, "200 OK", text, [f"Content-Length: {len(text)}"])
            elif url.path == "/echo":
                reply(conn, "200 OK", body, [f"Content-Length: {len(body)}"])
            elif url.path == "/close":
                reply(conn, "200 OK", b"closing", ["Connection: close"])
                conn.unwrap().close()
                return
            elif url.path == "/truncate":
                reply(conn, "200 OK", b"cut", ["Connection: close"])
                raw.close()
                return
            elif url.path == "/redirect":
                to = parse_qs(url.query)["to"][0]
                reply(conn, "302 Found", b"", [f"Location: {to}", "Content-Length: 0"])
            else:
                reply(conn, "404 Not Found", b"", ["Content-Length: 0"])
    except (ssl.SSLError, OSError):
        raw.close()


while True:
    client, _ = listener.accept()
    threading.Thread(target=serve, args=(client,), daemon=True).start()
