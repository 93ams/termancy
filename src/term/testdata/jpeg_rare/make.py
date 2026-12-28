# Regenerates the JPEGs few programs write, and their reference pixels (image.zig's tests):
#   CJPEG=.../cjpeg DJPEG=.../djpeg JPEG=.../jpeg \
#     uv run --python 3.12 --with numpy python make.py
# The first two are libjpeg-turbo's (3.1.2, built from source): no other version than 3 reads
# and writes all it is used for. `jpeg` is the ISO reference software, for what libjpeg-turbo
# does not write: github.com/thorfdbg/libjpeg at c719010 (1.70; 1.71 writes no lossless ones).
# `<name>.rgb` is what the tool decodes, as raw 8-bit RGB, rows top to bottom: of 12 bits, the
# nearest 8 (v / 16); of a lossless image, the top 8, or fewer scaled up.
import os, subprocess, tempfile, numpy as np

here = os.path.dirname(os.path.abspath(__file__))


def pattern(w, h, maximum, smooth):
    y, x = np.mgrid[0:h, 0:w].astype(np.float64)
    r = x / max(1, w - 1)
    g = y / max(1, h - 1)
    b = 0.5 + 0.4 * np.sin(x / 3) * np.cos(y / 4)
    disc = (x - w * 0.6) ** 2 + (y - h * 0.4) ** 2 < (min(w, h) * 0.3) ** 2
    if smooth:
        b = 1 - r / 2
    else:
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


def make(name, w, h, *args, bits=8, gray=False, flat=False, reduce=None, iso=False,
         smooth=False):
    maximum = (1 << bits) - 1
    img = pattern(w, h, maximum, smooth)
    if flat:
        img[:] = img[0, 0]
    if gray:
        img = img[:, :, 2:]
    if iso:
        jpg, out = by_iso(ppm(img, maximum), args)
    else:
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


def by_iso(source, args):
    with tempfile.TemporaryDirectory() as d:
        paths = [os.path.join(d, n) for n in ("in.ppm", "out.jpg", "out.ppm")]
        open(paths[0], "wb").write(source)
        subprocess.run([os.environ["JPEG"], *args, *paths[:2]], stdout=subprocess.PIPE, check=True)
        subprocess.run([os.environ["JPEG"], *paths[1:]], stdout=subprocess.PIPE, check=True)
        return tuple(open(path, "rb").read() for path in paths[1:])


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
make("dnl_33x17_444", 33, 17, "-q", "90", "-h", "-n", iso=True)
make("dnl_lossless_33x17", 33, 17, "-p", "-c", "-n", iso=True)
# Heights of whole MCUs: the reference software's own decoder gets the last row wrong else.
# Smooth: at edges the two programs' ways to interpolate halved colors differ by more.
make("lossless_33x18_420", 33, 18, "-p", "-c", "-s", "1x1,2x2,2x2", iso=True, smooth=True)
make("lossless_rst_33x18_422", 33, 18, "-p", "-c", "-z", "34", "-s", "1x1,2x1,2x1", iso=True,
     smooth=True)
for name, *args in ("", "-s", "1x1,2x2,2x2"), ("rst_", "-z", "33"):
    make("lossless_arithmetic_%s33x18" % name, 33, 18, "-p", "-c", "-a", *args, iso=True,
         smooth=not name)
make("lossless_arithmetic_16bit_33x18", 33, 18, "-p", "-c", "-a", bits=16, iso=True,
     reduce=lambda v: v >> 8)
# "-c" (RGB): converting colors makes more of the 1 that the programs' rounding differs by.
make("hierarchical_33x17_420", 33, 17, "-q", "90", "-h", "-c", "-y", "2", "-s",
     "1x1,2x2,2x2", iso=True, smooth=True)
make("hierarchical_arithmetic_prog_33x17", 33, 17, "-q", "90", "-a", "-v", "-c", "-y", "3",
     iso=True)
make("hierarchical_deep_33x17", 33, 17, "-q", "90", "-h", "-c", "-y", "2", bits=12, iso=True,
     reduce=nearest)
make("hierarchical_lossless_33x17", 33, 17, "-p", "-h", "-c", "-y", "2", iso=True)
make("hierarchical_residue_33x17", 33, 17, "-q", "80", "-a", "-c", "-y", "1", iso=True)
