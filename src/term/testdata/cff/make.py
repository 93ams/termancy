# Regenerates the CFF test fonts and their outlines as FreeType reads them (cff.zig's tests):
#   uv run --python 3.12 --with fonttools --with freetype-py python make.py
# `name.otf` has a glyph for each kind of operator, with a width before the first or not,
# and local and global subroutines; `cid.otf` is CID-keyed, its two fonts' local subroutines
# drawing differently, chosen by an FDSelect of ranges (`cid0.otf`: the same, of an array).
# `seac.otf` has letters made of a letter and an accent by endchar's four operands.
# `<font>.txt`: `G<glyph>`, then a segment a line, its points in font units.
import os
import freetype as ft
from fontTools.cffLib import (
    FDArrayIndex, FDSelect, FontDict, GlobalSubrsIndex, PrivateDict, SubrsIndex)
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.psCharStrings import T2CharString

here = os.path.dirname(os.path.abspath(__file__))

box = "100 0 rmoveto 200 hlineto 300 vlineto -200 hlineto "
glyphs = {
    ".notdef": box + "endchar",
    "lines": "650 10 20 rmoveto 30 40 -50 60 rlineto 10 20 30 40 hlineto "
             "-10 -20 -30 vlineto endchar",
    "space": "650 endchar",
    "hints": "7 0 20 100 20 hstemhm 0 30 50 30 60 9 hintmask 1010000 "
             "10 hmoveto 50 60 rlineto 20 vlineto cntrmask 0100000 5 vmoveto "
             "30 30 -30 30 rlineto endchar",
    "stems": "0 20 hstem 10 30 vstem 5 hmoveto 40 40 40 vlineto endchar",
    "curves": "1 2 rmoveto 10 20 30 40 50 -60 -1 -2 -3 40 -5 60 rrcurveto "
              "10 20 30 40 50 60 -70 -80 rcurveline "
              "5 6 7 8 9 10 11 12 13 14 rlinecurve endchar",
    "axes": "20 30 rmoveto 5 10 20 30 40 50 60 70 80 vvcurveto 10 20 30 40 vvcurveto "
            "5 10 20 30 40 50 60 70 80 hhcurveto 10 20 30 -40 hhcurveto endchar",
    "turns": "40 hmoveto 10 20 30 40 5 hvcurveto 10 20 30 40 11 21 31 41 vhcurveto "
             "10 20 30 40 11 21 31 41 7 hvcurveto 10 20 30 40 -5 vhcurveto "
             "10 20 30 40 11 21 31 41 1 2 3 4 hvcurveto endchar",
    "flexes": "10 10 rmoveto 10 20 5 30 30 20 10 hflex "
              "10 1 20 5 30 0 30 0 20 -5 10 -1 50 flex "
              "10 1 20 5 30 30 20 -5 10 hflex1 10 1 20 5 30 0 30 0 20 -5 10 flex1 "
              "1 10 5 20 0 30 0 30 -5 20 -10 flex1 endchar",
    "calls": "10 20 rmoveto -107 callsubr -106 callgsubr endchar",
    "ends": "10 20 rmoveto -105 callsubr",
    "half": "10.5 20.25 rmoveto 30.5 hlineto 1000 -1000 rlineto 300 vlineto endchar",
}
# Every arithmetic operator, their results used as coordinates.
glyphs["math"] = (
    "3 4 add 20 6 sub rmoveto 7 2 div 4 mul 81 sqrt rlineto -5 abs 5 neg rlineto "
    "1 8 9 drop exch rlineto 10 20 1 2 ifelse 10 20 2 1 ifelse rlineto "
    "33 4 put 4 get dup rlineto 11 12 1 index sub rlineto "
    "1 2 3 4 5 6 6 2 roll rrcurveto 1 2 3 4 5 6 6 -1 roll rrcurveto "
    "1 0 and 1 1 or rlineto 0 not 40 mul 5 5 eq 60 mul rlineto endchar")
subrs = ["40 hlineto -106 callsubr return", "50 60 rlineto return",
         "10 20 rlineto endchar"]
gsubrs = ["return", "7 -107 callgsubr 8 9 10 rlineto return"]


def program(text):
    out = []
    for word in text.split():
        try:
            out.append(float(word) if "." in word else int(word))
        except ValueError:
            out.append(word)
    # A mask's bits follow it as bytes.
    for i, word in enumerate(out):
        if word in ("hintmask", "cntrmask"):
            out[i + 1] = bytes([int(str(out[i + 1]).zfill(7) + "0", 2)])
    return out


def charstring(text, private=None, glob=None):
    code = T2CharString(program=program(text), private=private, globalSubrs=glob)
    code.compile()
    return code


def build(names, codes):
    fb = FontBuilder(1000, isTTF=False)
    fb.setupGlyphOrder(names)
    fb.setupCharacterMap({ord("A") + i: n for i, n in enumerate(names[1:])})
    fb.setupCFF("Test", {"FullName": "Test"}, codes, {})
    fb.setupHorizontalMetrics({n: (600, 0) for n in names})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "Test", "styleName": "Regular"})
    fb.setupPost()
    fb.setupOS2()
    return fb.font


def local(private, codes):
    private.Subrs = SubrsIndex()
    for code in codes:
        private.Subrs.append(charstring(code))


def save(font, name):
    # Only what a glyph needs, so the files stay small.
    for tag in ("OS/2", "name", "post"):
        del font[tag]
    path = os.path.join(here, name + ".otf")
    font.recalcTimestamp = font.recalcBBoxes = False
    font["head"].created = font["head"].modified = 0
    font.save(path)
    with open(os.path.join(here, name + ".txt"), "w") as out:
        face = ft.Face(path)
        for g in range(face.num_glyphs):
            out.write("G%d\n" % g)
            write(face, g, out)


def write(face, g, out):
    face.load_glyph(g, ft.FT_LOAD_NO_SCALE | ft.FT_LOAD_NO_HINTING)
    at = [None, None]

    def segment(*points):
        if len(points) == 1 and points[0] == at[1]:
            return
        out.write(" ".join("%d %d" % p for p in (at[1],) + points) + "\n")
        at[1] = points[-1]

    def move(p, _):
        if at[0]:
            segment(at[0])
        at[0] = at[1] = (p.x, p.y)

    def cubic(a, b, c, _):
        segment((a.x, a.y), (b.x, b.y), (c.x, c.y))

    face.glyph.outline.decompose(
        None, move, lambda p, _: segment((p.x, p.y)), None, cubic)
    if at[0]:
        segment(at[0])


font = build(list(glyphs), {n: charstring(t) for n, t in glyphs.items()})
cff = font["CFF "].cff
cff.GlobalSubrs.items = [charstring(t) for t in gsubrs]
local(cff.topDictIndex[0].Private, subrs)
save(font, "name")

# Named out of the encoding's order; `Aacute` with a width, `adieresis` calling subroutines.
parts = {
    ".notdef": box + "endchar",
    "acute": "0 5 hstem 100 500 rmoveto 40 80 -20 10 rlineto endchar",
    "Aacute": "650 70 -30 65 194 endchar",
    "A": "10 0 rmoveto 100 400 100 -400 rlineto endchar",
    "a": "20 0 rmoveto -107 callsubr 80 vlineto endchar",
    "adieresis": "-15 25.5 97 200 endchar",
    "dieresis": "30 520 rmoveto -107 callsubr 30 vlineto 60 0 rmoveto 30 40 hlineto endchar",
    "germandbls": "40 hmoveto 30 40 50 hlineto endchar",
    "moved": "5 6 251 65 endchar",
}
font = build(list(parts), {n: charstring(t) for n, t in parts.items()})
local(font["CFF "].cff.topDictIndex[0].Private, ["50 hlineto return"])
save(font, "seac")

for name, form in (("cid", 3), ("cid0", 0)):
    names = [".notdef"] + ["cid%05d" % i for i in range(1, 5)]
    calls = "10 20 rmoveto -107 callsubr endchar"
    font = build(names, {n: charstring(calls) for n in names})
    cff = font["CFF "].cff
    top = cff.topDictIndex[0]
    top.ROS = ("Adobe", "Identity", 0)
    top.CIDCount = 5
    top.FDArray = FDArrayIndex()
    for codes in (["100 200 -50 60 rlineto return"], ["70 80 90 hlineto return"]):
        fd = FontDict()
        fd.FontName = "Test"
        fd.Private = PrivateDict()
        local(fd.Private, codes)
        top.FDArray.append(fd)
    top.FDSelect = FDSelect(format=form)
    top.FDSelect.gidArray = [0, 0, 1, 1, 0]
    top.CharStrings.fdArray = top.FDArray
    top.CharStrings.fdSelect = top.FDSelect
    del top.Private
    del top.CharStrings.private
    save(font, name)
