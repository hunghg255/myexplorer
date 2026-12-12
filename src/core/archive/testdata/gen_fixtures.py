#!/usr/bin/env python3
"""Regenerates the archive test fixtures (needs py7zr and pyzipper):
    python3 -m venv v && v/bin/pip install py7zr pyzipper
    v/bin/python src/core/archive/testdata/gen_fixtures.py
`gen(n)` and `text(n)` must match those in testutil.zig."""
import bz2, io, lzma, os, struct, subprocess, zipfile
import tempfile
import py7zr, pyzipper

HERE = os.path.dirname(os.path.abspath(__file__))

def gen(n):
    out = bytearray()
    x = 12345
    i = 0
    while len(out) < n:
        if i % 3 != 2:
            out += ("line %d lorem ipsum %d\n" % (i, i * 7 % 13)).encode()
        else:
            out += b"\xe8" + struct.pack("<I", (i * 16) & 0xFFFF)
            for _ in range(6):
                x = (x * 1103515245 + 12345) & 0x7FFFFFFF
                out.append((x >> 16) & 0xFF)
        i += 1
    return bytes(out[:n])

def text(n):
    out = bytearray()
    i = 0
    while len(out) < n:
        out += ("line %d lorem ipsum %d\n" % (i, i * 7 % 13)).encode()
        i += 1
    return bytes(out[:n])

def put(name, data):
    with open(os.path.join(HERE, name), "wb") as f:
        f.write(data)

FILES = {
    "hello.txt": b"Hello, 7z!\n",
    "sub/note.md": gen(5000),
    "sub/empty.txt": b"",
}

def make7z(name, filters, password=None, header_encryption=False):
    buf = io.BytesIO()
    with py7zr.SevenZipFile(buf, "w", filters=filters, password=password, header_encryption=header_encryption) as z:
        with tempfile.TemporaryDirectory() as tmp:
            os.mkdir(os.path.join(tmp, "emptydir"))
            os.utime(os.path.join(tmp, "emptydir"), (1700000000, 1700000000))
            z.write(os.path.join(tmp, "emptydir"), "emptydir")
        for k, v in FILES.items():
            z.writestr(v, k)
    put(name, buf.getvalue())

def main():
    put("gen.lzma", lzma.compress(gen(20000), format=lzma.FORMAT_ALONE))
    put("gen.lzma2", lzma.compress(gen(60000), format=lzma.FORMAT_RAW, filters=[{"id": lzma.FILTER_LZMA2, "dict_size": 1 << 16}]))
    put("gen.xz", lzma.compress(gen(30000), format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64))
    put("gen_bcj.xz", lzma.compress(gen(30000), format=lzma.FORMAT_XZ, filters=[{"id": lzma.FILTER_X86}, {"id": lzma.FILTER_LZMA2}]))
    put("gen.bz2", bz2.compress(text(210000), 1))
    put("runs.bz2", bz2.compress(b"a" * 1000 + b"b" * 4 + b"c" * 5 + b"xyz" + b"d" * 259 + b"e" * 3, 9))
    make7z("lzma2.7z", [{"id": py7zr.FILTER_LZMA2, "preset": 7}])
    make7z("bcj_lzma.7z", [{"id": py7zr.FILTER_X86}, {"id": py7zr.FILTER_LZMA}])
    make7z("copy.7z", [{"id": py7zr.FILTER_COPY}])
    make7z("bzip2.7z", [{"id": py7zr.FILTER_BZIP2}])
    make7z("deflate.7z", [{"id": py7zr.FILTER_DEFLATE}])
    make7z("aes.7z", [{"id": py7zr.FILTER_LZMA2}, {"id": py7zr.FILTER_CRYPTO_AES256_SHA256}], password="secret")
    make7z("aes_hdr.7z", [{"id": py7zr.FILTER_LZMA2}, {"id": py7zr.FILTER_CRYPTO_AES256_SHA256}], password="secret", header_encryption=True)
    for strength, nm in ((pyzipper.WZ_AES, "aes256.zip"),):
        buf = io.BytesIO()
        with pyzipper.AESZipFile(buf, "w", compression=pyzipper.ZIP_DEFLATED, encryption=strength) as z:
            z.setpassword(b"secret")
            z.writestr("hello.txt", b"Hello, AES!\n")
            z.writestr("sub/note.md", gen(5000))
        put(nm, buf.getvalue())
    buf = io.BytesIO()
    with pyzipper.AESZipFile(buf, "w", compression=pyzipper.ZIP_STORED, encryption=pyzipper.WZ_AES) as z:
        z.setpassword(b"secret")
        z.setencryption(pyzipper.WZ_AES, nbits=128)
        z.writestr("hello.txt", b"Hello, AES!\n")
    put("aes128.zip", buf.getvalue())
    # ZipCrypto by Info-ZIP's zip (deflate) and without compression
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "hello.txt"), "wb") as f:
            f.write(b"Hello, ZipCrypto!\n")
        with open(os.path.join(tmp, "note.md"), "wb") as f:
            f.write(gen(5000))
        subprocess.run(["zip", "-q", "-P", "secret", "zc.zip", "hello.txt", "note.md"], cwd=tmp, check=True)
        subprocess.run(["zip", "-q", "-0", "-P", "secret", "zc0.zip", "hello.txt"], cwd=tmp, check=True)
        for nm in ("zc.zip", "zc0.zip"):
            with open(os.path.join(tmp, nm), "rb") as f:
                put(nm, f.read())
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_BZIP2) as z:
        z.writestr("b.txt", gen(3000))
    put("bzip2.zip", buf.getvalue())
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_LZMA) as z:
        z.writestr("l.txt", gen(3000))
    put("lzma.zip", buf.getvalue())
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("ok.txt", b"ok")
        z.writestr("../evil.txt", b"evil")
    put("slip.zip", buf.getvalue())

if __name__ == "__main__":
    main()
