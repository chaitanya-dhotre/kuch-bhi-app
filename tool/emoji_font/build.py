#!/usr/bin/env python3
"""Cuts Noto Color Emoji (OFL) into one small font per emoji version, for
phones whose own font is older (round 2, C19). lib/core/utils/emoji_fonts.dart
loads only the ones a phone needs.

  python3 tool/emoji_font/build.py NotoColorEmoji.ttf emoji-test.txt

The parts a joined emoji is built from (the fire in "heart on fire", a skin
tone, a person) have to be in the font too. On their own they would replace
the phone's drawing, so a last rule turns a part that joined nothing into "no
such character", and the phone's own font draws it.
"""
import pathlib
import re
import sys

from fontTools import subset
from fontTools.otlLib import builder as otl
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import otTables as ot

VERSIONS = ['13.1', '14.0', '15.0', '15.1', '16.0', '17.0']
ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / 'assets/fonts/NotoEmoji'


def sequences(listing):
    out = {v: [] for v in VERSIONS}
    for line in open(listing, encoding='utf-8'):
        m = re.match(r'([0-9A-F ]+?)\s*;\s*\S+\s*#\s*\S+\s+E(\d+\.\d+)', line)
        if m and m[2] in out:
            out[m[2]].append([int(c, 16) for c in m[1].split()])
    return out


def cut(source, version, seqs):
    options = subset.Options()
    options.layout_features = ['*']
    options.notdef_outline = True
    options.name_IDs = [0, 1, 2, 5, 13, 14]
    font = TTFont(source)
    s = subset.Subsetter(options)
    wanted = {c for q in seqs for c in q}
    s.populate(unicodes=wanted)
    # Every glyph those characters can form is kept by the closure; drop the
    # joined ones this version doesn't list.
    s.subset(font)
    keep = joined(font, seqs)
    cmap = font.getBestCmap()
    singles = {q[0] for q in seqs if len([c for c in q if c != 0xFE0F]) == 1}
    drop_ligatures(font, keep)
    s2 = subset.Subsetter(options)
    s2.populate(unicodes=wanted, glyphs=[])
    s2.subset(font)
    cmap = font.getBestCmap()
    parts = {cmap[c] for c in wanted if c in cmap and c not in singles}
    parts -= {cmap[c] for c in singles if c in cmap}
    step_aside(font, sorted(parts))
    out = OUT / f'NotoEmoji{version.replace(".", "_")}.ttf'
    font.save(out)
    print(version, len(seqs), 'sequences,', out.stat().st_size, 'bytes,', len(parts), 'parts')


def ligature_tables(font):
    for lookup in font['GSUB'].table.LookupList.Lookup:
        for sub in lookup.SubTable:
            sub = getattr(sub, 'ExtSubTable', sub)
            if sub.LookupType == 4:
                yield sub


def joined(font, seqs):
    """The joined glyphs of [seqs], found by shaping them."""
    import io
    import uharfbuzz as hb
    data = io.BytesIO()
    font.save(data)
    face = hb.Face(data.getvalue())
    hbf = hb.Font(face)
    order = font.getGlyphOrder()
    keep = set()
    for q in seqs:
        buf = hb.Buffer()
        buf.add_codepoints(q)
        buf.guess_segment_properties()
        hb.shape(hbf, buf)
        keep |= {order[i.codepoint] for i in buf.glyph_infos}
    return keep


def drop_ligatures(font, keep):
    for sub in ligature_tables(font):
        for first, ligs in list(sub.ligatures.items()):
            ligs = [x for x in ligs if x.LigGlyph in keep or used(font, x.LigGlyph)]
            if ligs:
                sub.ligatures[first] = ligs
            else:
                del sub.ligatures[first]


def used(font, glyph):
    """A half-joined glyph that another rule goes on from."""
    for sub in ligature_tables(font):
        if glyph in sub.ligatures:
            return True
        if any(glyph in x.Component for ligs in sub.ligatures.values() for x in ligs):
            return True
    return False


def step_aside(font, parts):
    if not parts:
        return
    gsub = font['GSUB'].table
    lookup = otl.buildLookup([otl.buildSingleSubstSubtable({g: '.notdef' for g in parts})])
    gsub.LookupList.Lookup.append(lookup)
    index = len(gsub.LookupList.Lookup) - 1
    gsub.LookupList.LookupCount = index + 1
    for record in gsub.FeatureList.FeatureRecord:
        record.Feature.LookupListIndex.append(index)
        record.Feature.LookupCount += 1


def main():
    source, listing = sys.argv[1:3]
    OUT.mkdir(parents=True, exist_ok=True)
    for version, seqs in sequences(listing).items():
        cut(source, version, seqs)


main()
