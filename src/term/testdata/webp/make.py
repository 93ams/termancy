# Regenerates the WebP test images, and prints the table of them in webp.zig: each one's size
# and the CRC-32 of its pixels (RGBA) as libwebp decodes them.
#   uv run --python 3.12 --with pillow --with numpy python make.py
# Encoded and decoded by the libwebp that Pillow brings, called directly, as Pillow does not
# offer the simple loop filter, segments, or partitions.
import ctypes as C
import glob
import os
import struct
import zlib

import numpy as np
import PIL

here = os.path.dirname(os.path.abspath(__file__))
libs = os.path.join(os.path.dirname(PIL.__file__), "..", "pillow.libs")
C.CDLL(glob.glob(libs + "/libsharpyuv*")[0], C.RTLD_GLOBAL)
lib = C.CDLL(glob.glob(libs + "/libwebp-*")[0])
lib.WebPDecodeRGBA.restype = C.c_void_p
i, f, p, u = C.c_int, C.c_float, C.c_void_p, C.c_uint32


class Config(C.Structure):  # encode.h, WebPConfig
    _fields_ = [(n, f if n in ("quality", "target_PSNR") else i) for n in """
        lossless quality method image_hint target_size target_PSNR segments sns_strength
        filter_strength filter_sharpness filter_type autofilter alpha_compression
        alpha_filtering alpha_quality pass_ show_compressed preprocessing partitions
        partition_limit emulate_jpeg_size thread_level low_memory near_lossless exact
        use_delta_palette use_sharp_yuv qmin qmax""".split()] + [("room", i * 8)]


class Picture(C.Structure):  # WebPPicture
    _fields_ = [
        ("use_argb", i), ("colorspace", i), ("width", i), ("height", i), ("planes", p * 3),
        ("strides", i * 2), ("a", p), ("a_stride", i), ("pad1", u * 2), ("argb", p),
        ("argb_stride", i), ("pad2", u * 3), ("writer", p), ("custom", p), ("room", p * 64)]


class Memory(C.Structure):  # WebPMemoryWriter
    _fields_ = [("mem", p), ("size", C.c_size_t), ("room", p * 4)]


def encode(rgba, **options):
    config = Config()
    quality = f(options.pop("quality", 75.0))
    assert lib.WebPConfigInitInternal(C.byref(config), 0, quality, 0x0210)
    for name, value in options.items():
        setattr(config, name, value)
    assert lib.WebPValidateConfig(C.byref(config))
    picture = Picture()
    assert lib.WebPPictureInitInternal(C.byref(picture), 0x0210)
    picture.height, picture.width = rgba.shape[:2]
    picture.use_argb = config.lossless
    data = rgba.tobytes()
    assert lib.WebPPictureImportRGBA(C.byref(picture), data, picture.width * 4)
    memory = Memory()
    lib.WebPMemoryWriterInit(C.byref(memory))
    picture.writer = C.cast(lib.WebPMemoryWrite, p)
    picture.custom = C.cast(C.pointer(memory), p)
    assert lib.WebPEncode(C.byref(config), C.byref(picture))
    out = C.string_at(memory.mem, memory.size)
    lib.WebPPictureFree(C.byref(picture))
    lib.WebPMemoryWriterClear(C.byref(memory))
    return out


def decode(data):
    w, h = i(), i()
    out = lib.WebPDecodeRGBA(data, C.c_size_t(len(data)), C.byref(w), C.byref(h))
    pixels = np.frombuffer(C.string_at(out, w.value * h.value * 4), np.uint8)
    lib.WebPFree(p(out))
    return pixels.reshape(h.value, w.value, 4)


def save(name, data, pixels):
    open(os.path.join(here, name + ".webp"), "wb").write(data)
    height, width = pixels.shape[:2]
    print('    .{ "%s", %d, %d, 0x%08x },' % (name, width, height, zlib.crc32(pixels.tobytes())))


def both(name, rgba, **options):
    data = encode(rgba, **options)
    save(name, data, decode(data))


def pattern(w, h, alpha):
    y, x = np.mgrid[0:h, 0:w].astype(np.float64)
    r = 255 * x / max(1, w - 1)
    g = 255 * y / max(1, h - 1)
    b = 128 + 100 * np.sin(x / 3) * np.cos(y / 4)
    a = np.clip(300 - 9 * np.hypot(x - w / 2, y - h / 2), 0, 255) if alpha else r * 0 + 255
    disc = (x - w * 0.6) ** 2 + (y - h * 0.4) ** 2 < (min(w, h) * 0.3) ** 2
    r[disc], g[disc], b[disc] = 230, 40, 200
    return np.clip(np.stack([r, g, b, a], -1), 0, 255).astype(np.uint8)


def chunk(name, body):
    return name + struct.pack("<I", len(body)) + body + b"\0" * (len(body) % 2)


def size(n):
    return struct.pack("<I", n)[:3]


opaque, faded = pattern(33, 35, False), pattern(33, 35, True)
noise = np.random.default_rng(3).integers(0, 256, (16, 40, 4)).astype(np.uint8)
levels = lambda n: (opaque[..., :1] // (256 // n) * np.array([9, 5, 3, 0], np.uint8)
                    + np.array([0, 60, 0, 255], np.uint8)).astype(np.uint8)
both("lossless", opaque, lossless=1, method=6)
both("lossless_alpha", faded, lossless=1, exact=1)
both("lossless_noise", noise, lossless=1, exact=1)
both("lossless_2", levels(2), lossless=1)
both("lossless_4", levels(4), lossless=1)
both("lossless_16", levels(16), lossless=1)
both("lossy", opaque)
both("lossy_low", opaque, quality=10.0, method=6, segments=4, filter_sharpness=5,
     filter_strength=80)
both("lossy_simple", opaque, quality=40.0, filter_type=0, filter_strength=60, partitions=2)
both("lossy_alpha", faded, alpha_filtering=2)
both("lossy_alpha_raw", faded, alpha_compression=0, alpha_filtering=1)

# Two frames; the first is smaller than the canvas, and not at its corner.
first, second = encode(faded), encode(noise, lossless=1)
frames = b"".join(
    chunk(b"ANMF", size(x // 2) + size(y // 2) + size(w - 1) + size(h - 1) + size(100) + b"\0"
          + data[data.index(b"ALPH") if b"ALPH" in data else 12:])
    for x, y, w, h, data in ((6, 4, 33, 35, first), (0, 0, 40, 16, second)))
body = (b"WEBP" + chunk(b"VP8X", b"\x12\0\0\0" + size(47) + size(41))
        + chunk(b"ANIM", b"\xff\xff\xff\xff\0\0") + frames)
canvas = np.zeros((42, 48, 4), np.uint8)
canvas[4:39, 6:39] = decode(first)
save("animated", chunk(b"RIFF", body), canvas)
