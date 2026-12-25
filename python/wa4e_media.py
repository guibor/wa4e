# SPDX-License-Identifier: MIT
"""Submit one bounded clipboard PNG to the existing wacli sync owner."""
import base64
import hashlib
from pathlib import Path
import struct
import tempfile
import zlib


MAX_IMAGE = 8 * 1024 * 1024
PNG = b"\x89PNG\r\n\x1a\n"


def _decode_png(encoded):
    """Check dimensions and the complete PNG envelope before calling wacli."""
    if not isinstance(encoded, str) or len(encoded) > 4 * ((MAX_IMAGE + 2) // 3):
        raise ValueError()
    data = base64.b64decode(encoded, validate=True)
    if not 57 <= len(data) <= MAX_IMAGE or not data.startswith(PNG):
        raise ValueError()
    width, height = struct.unpack_from(">II", data, 16)
    if not (1 <= width <= 8192 and 1 <= height <= 8192 and width * height <= 24 * 1024 ** 2):
        raise ValueError()
    offset = 8
    pixels = False
    while offset + 12 <= len(data):
        size, kind = struct.unpack_from(">I4s", data, offset)
        end = offset + 8 + size
        if end + 4 > len(data) or (zlib.crc32(data[offset + 4:end])
                                  != struct.unpack_from(">I", data, end)[0]):
            raise ValueError()
        if offset == 8 and (kind != b"IHDR" or size != 13):
            raise ValueError()
        if offset != 8 and kind == b"IHDR":
            raise ValueError()
        if kind == b"IDAT" and size:
            pixels = True
        if kind == b"IEND":
            if not size and pixels and end + 4 == len(data):
                return data
            break
        offset = end + 4
    raise ValueError()


def send_image(server, params, request, previous_row):
    """Use only the bridge-validated recipient and reply, never a client path."""
    try:
        png = _decode_png(params["image_png"])
    except (KeyError, ValueError):
        raise server.RequestError("Invalid or oversized clipboard PNG") from None
    # v0.26.1 opens a path in its own process. Keep it private until the
    # delegate returns, including when it refuses, times out or disconnects.
    sent = None
    attempted = False
    try:
        with tempfile.TemporaryDirectory(prefix="wa4e-send-") as directory:
            file = Path(directory) / "image.png"
            with file.open("xb") as output:
                file.chmod(0o600)
                output.write(png)
            payload = {"kind": "file", "to": request["to"], "file": str(file),
                       "filename": file.name, "mime": "image/png", "as": "image",
                       "caption": request["message"], "max_size_bytes": MAX_IMAGE}
            for key in ("reply_to", "reply_to_sender"):
                if key in request:
                    payload[key] = request[key]
            attempted = True
            sent = server._write(payload, previous_row=previous_row,
                                 image_sha256=hashlib.sha256(png).digest())
    except OSError:
        # Never invite a retry after the delegate has acknowledged delivery.
        if sent is None and attempted:
            raise server.Unconfirmed("Operation unconfirmed. Check WhatsApp before retrying") from None
        if sent is None:
            raise server.RequestError("Cannot prepare a private image file") from None
    return sent
