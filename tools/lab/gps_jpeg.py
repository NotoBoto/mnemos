"""Check 17 (plan/STAGE_01.md): adds an EXIF block with GPS tags to a JPEG.

The coordinates are fixed public test values (the Eiffel Tower), never the
user's location. Usage: python tools/lab/gps_jpeg.py <in.jpg> <out.jpg>
Prints the SHA-256 of the result.
"""
import hashlib
import struct
import sys


def rational3(d, m, s):
    return b"".join(struct.pack(">II", v, 1) for v in (d, m, s))


def exif_gps():
    # TIFF, big endian. IFD0 at 8: one entry (GPSInfo pointer).
    ifd0_off = 8
    gps_off = ifd0_off + 2 + 12 + 4
    gps_entries = 5
    data_off = gps_off + 2 + gps_entries * 12 + 4
    lat = rational3(48, 51, 30)
    lon = rational3(2, 17, 40)
    tiff = b"MM" + struct.pack(">HI", 42, ifd0_off)
    tiff += struct.pack(">H", 1)
    tiff += struct.pack(">HHII", 0x8825, 4, 1, gps_off)
    tiff += struct.pack(">I", 0)
    tiff += struct.pack(">H", gps_entries)
    tiff += struct.pack(">HHI", 0x0000, 1, 4) + bytes([2, 3, 0, 0])
    tiff += struct.pack(">HHI", 0x0001, 2, 2) + b"N\0\0\0"
    tiff += struct.pack(">HHII", 0x0002, 5, 3, data_off)
    tiff += struct.pack(">HHI", 0x0003, 2, 2) + b"E\0\0\0"
    tiff += struct.pack(">HHII", 0x0004, 5, 3, data_off + len(lat))
    tiff += struct.pack(">I", 0)
    tiff += lat + lon
    body = b"Exif\0\0" + tiff
    return b"\xff\xe1" + struct.pack(">H", len(body) + 2) + body


def main():
    src, dst = sys.argv[1], sys.argv[2]
    data = open(src, "rb").read()
    assert data[:2] == b"\xff\xd8", "not a JPEG"
    out = data[:2] + exif_gps() + data[2:]
    open(dst, "wb").write(out)
    print(hashlib.sha256(out).hexdigest())


if __name__ == "__main__":
    main()
