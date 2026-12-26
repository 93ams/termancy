# Regenerates the JPEGs few programs write, and their reference pixels (image.zig's tests):
#   CJPEG=.../cjpeg DJPEG=.../djpeg uv run --python 3.12 --with numpy python make.py
# Both tools are libjpeg-turbo's (3.1.2, built from source): no other version than 3 reads and
# writes them all. `<name>.rgb` is what djpeg decodes, as raw 8-bit RGB, rows top to bottom:
# of 12 bits, the nearest 8 (v / 16); of a lossless image, the top 8, or fewer scaled up.
import os, subprocess, numpy as np

here = os.path.dirname(os.path.abspath(__file__))


def pattern(w, h, maximum):
    y, x = np.mgrid[0:h, 0:w].astype(np.float64)
    r = x / max(1, w - 1)
    g = y / max(1, h - 1)
    b = 0.5 + 0.4 * np.sin(x / 3) * np.cos(y / 4)
    disc = (x - w * 0.6) ** 2 + (y - h * 0.4) ** 2 < (min(w, h) * 0.3) ** 2
    r[disc], g[disc], b[disc] = 0.9, 0.16, 0.78
    return np.round(np.stack([r, g, b], -1) * maximum).astype(np.int64)


def ppm(img, maximum):
    kind = b"P6" if img.shape[2] == 3 else b"P5"
    head = b"%s\n%d %d\n%d\n" % (kind, img.shape[1], img.shape[0], maximum)
    return head + img.astype(">u2" if maximum > 255 else "u1").tobytes()


def read(data):
    kind, w, h, maximum, rest = header(data)
    w, h, maximum = int(w), int(h), int(maximum)
    v = np.frombuffer(rest, ">u2" if maximum > 255 else "u1").reshape(h, w, -1).astype(np.int64)
    return np.repeat(v, 3, 2) if kind == b"P5" else v


def header(data):
    fields, at = [], 0
    while len(fields) < 4:
        end = at
        while data[end:end + 1] not in (b" ", b"\n"):
            end += 1
        fields.append(data[at:end])
        at = end + 1
    return fields + [data[at:]]


def make(name, w, h, *args, bits=8, gray=False, flat=False, reduce=None):
    maximum = (1 << bits) - 1
    img = pattern(w, h, maximum)
    if flat:
        img[:] = img[0, 0]
    if gray:
        img = img[:, :, 2:]
    if bits != 8:
        args = ("-precision", str(bits)) + args
    jpg = subprocess.run([os.environ["CJPEG"], *args], input=ppm(img, maximum),
                         stdout=subprocess.PIPE, check=True).stdout
    out = subprocess.run([os.environ["DJPEG"], "-pnm"], input=jpg,
                         stdout=subprocess.PIPE, check=True).stdout
    open(os.path.join(here, name + ".jpg"), "wb").write(jpg)
    v = read(out)
    v = reduce(v) if reduce else v
    open(os.path.join(here, name + ".rgb"), "wb").write(v.astype("u1").tobytes())
    print(name, len(jpg))


def nearest(v):
    return np.minimum((v + 8) >> 4, 255)


make("deep_33x17_420", 33, 17, "-quality", "90", bits=12, reduce=nearest)
make("deep_prog_33x17_444", 33, 17, "-quality", "95", "-progressive", "-sample", "1x1",
     bits=12, reduce=nearest)
make("deep_gray_33x17", 33, 17, "-quality", "100", bits=12, gray=True, reduce=nearest)
for predictor in "1234567":
    make("lossless_9x7_" + predictor, 9, 7, "-lossless", predictor, gray=True)
make("lossless_rst_33x17", 33, 17, "-lossless", "7", "-restart", "3")
make("lossless_4bit_33x17", 33, 17, "-lossless", "4", bits=4, reduce=lambda v: v * 17)
make("lossless_12bit_33x17", 33, 17, "-lossless", "6,1", bits=12, reduce=lambda v: v >> 4)
make("lossless_16bit_33x17", 33, 17, "-lossless", "5", bits=16, reduce=lambda v: v >> 8)
for kind, args in ("", ()), ("prog_", ("-progressive",)), ("rst_", ("-restart", "2B")):
    make("arithmetic_" + kind + "33x17_420", 33, 17, "-quality", "90", "-arithmetic", *args)
make("arithmetic_deep_prog_33x17_444", 33, 17, "-quality", "95", "-arithmetic", "-progressive",
     "-sample", "1x1", bits=12, reduce=nearest)
make("arithmetic_flat_200x120", 200, 120, "-arithmetic", flat=True)
