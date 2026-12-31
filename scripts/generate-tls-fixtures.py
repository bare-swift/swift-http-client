#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Copyright (c) 2026 The bare-swift Project Authors.
"""Writes Tests/HTTPClientTests/Fixtures/tls: a test CA (ca.der), and server
certificates with keys for the TLS tests: `server` (localhost and 127.0.0.1),
`expired` (valid for one day in 2020), `wrong-name` (example.com only) and
`untrusted` (from another CA). Needs python's cryptography. Run from the
package root."""
import datetime
import ipaddress
import pathlib

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

out = pathlib.Path("Tests/HTTPClientTests/Fixtures/tls")
out.mkdir(parents=True, exist_ok=True)
now = datetime.datetime(2026, 1, 1)
forever = datetime.datetime(2126, 1, 1)


def name(cn):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])


def ca(cn):
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (x509.CertificateBuilder().subject_name(name(cn)).issuer_name(name(cn))
            .public_key(key.public_key()).serial_number(1).not_valid_before(now).not_valid_after(forever)
            .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
            .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
            .sign(key, hashes.SHA256()))
    return key, cert


def leaf(file, issuer, sans, start=now, end=forever):
    ca_key, ca_cert = issuer
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (x509.CertificateBuilder().subject_name(name("localhost")).issuer_name(ca_cert.subject)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(start).not_valid_after(end)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.SubjectAlternativeName(sans), critical=False)
            .sign(ca_key, hashes.SHA256()))
    (out / f"{file}.pem").write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    (out / f"{file}.key").write_bytes(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))


local = [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]
root = ca("bare-swift test CA")
(out / "ca.der").write_bytes(root[1].public_bytes(serialization.Encoding.DER))
leaf("server", root, local)
leaf("expired", root, local, datetime.datetime(2020, 1, 1), datetime.datetime(2020, 1, 2))
leaf("wrong-name", root, [x509.DNSName("example.com")])
leaf("untrusted", ca("another CA"), local)
