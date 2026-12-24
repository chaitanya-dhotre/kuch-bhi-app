#!/usr/bin/env python3
"""Builds the app's icon font and lib/core/theme/app_icons.dart (round 2, C23).

This list is the one place that says which drawing a name stands for. Phosphor
(MIT): bold outlines, `*` = the filled version for "on". One is our own.

  npm pack @phosphor-icons/core@2.1.1 && tar xf phosphor-icons-core-2.1.1.tgz
  pip install fonttools skia-pathops
  python3 tool/icon_font/build.py package

New icons go at the END: a code point never changes its meaning.
"""
import math
import pathlib
import sys

import pathops
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.svgLib.path import SVGPath

# name, drawing, what it means in the app
ICONS = [
    ('back', 'arrow-left', 'Back.'),
    ('close', 'x', 'Close, cancel, clear.'),
    ('more', 'dots-three-vertical', 'More actions.'),
    ('search', 'magnifying-glass', 'Search.'),
    ('settings', 'gear-six', 'Settings.'),
    ('add', 'plus', 'Add or start something new.'),
    ('chevronRight', 'caret-right', 'The row opens a page.'),
    ('chevronUp', 'caret-up', 'Previous, or slide up.'),
    ('chevronDown', 'caret-down', 'Next, or down to the newest.'),
    ('openOutside', 'arrow-square-out', 'Opens outside the app.'),
    ('link', 'link-simple', 'A web link.'),
    ('info', 'info', 'Information.'),
    ('error', 'warning-circle', 'Something is wrong here.'),
    ('warning', 'warning', 'Careful, or not sent.'),
    ('check', 'check', 'Done, chosen; one tick: sent.'),
    ('checkCircle', 'check-circle', 'Finished.'),
    ('checkCircleOn', 'check-circle*', 'Picked, or a rule that is met.'),
    ('circle', 'circle', 'Not picked, or a rule not met yet.'),
    ('select', 'list-checks', 'Pick several.'),
    ('retry', 'arrow-clockwise', 'Try again.'),
    ('replay', 'arrow-counter-clockwise', 'Play again from the start.'),
    # Messages.
    ('waiting', 'clock', 'A message waiting to be sent. Nothing else uses a clock.'),
    ('delivered', 'checks', 'Two ticks: delivered, or read when blue.'),
    ('disappearing', None, 'Disappearing messages (our own drawing).'),
    ('reply', 'arrow-bend-up-left', 'Reply.'),
    ('forward', 'arrow-bend-up-right', 'Forward.'),
    ('copy', 'copy', 'Copy.'),
    ('delete', 'trash', 'Delete.'),
    ('deleted', 'prohibit', 'A message that was deleted.'),
    ('cancelSending', 'x-circle', 'Cancel sending.'),
    ('edit', 'pencil-simple', 'Edit, draw.'),
    ('star', 'star', 'Star, or starred messages.'),
    ('starOn', 'star*', 'Starred.'),
    ('pin', 'push-pin', 'Pin.'),
    ('pinOn', 'push-pin*', 'Pinned.'),
    ('markRead', 'check-circle', 'Mark a chat as read.'),
    ('markUnread', 'notification', 'Mark a chat as unread.'),
    ('chat', 'chat-circle', 'Chats.'),
    ('bell', 'bell', 'Notifications.'),
    ('mute', 'bell-slash', 'Muted, or notifications off.'),
    ('muteOn', 'bell-slash*', 'Mute is on.'),
    ('duration', 'hourglass', 'How long something lasts.'),
    ('calendar', 'calendar-blank', 'Days, weeks.'),
    # Composer and media.
    ('attach', 'paperclip', 'Attach.'),
    ('emoji', 'smiley', 'Emoji and stickers.'),
    ('keyboard', 'keyboard', 'Back to the keyboard.'),
    ('send', 'paper-plane-right*', 'Send.'),
    ('mic', 'microphone', 'Voice messages.'),
    ('micOn', 'microphone*', 'Record.'),
    ('camera', 'camera', 'Camera.'),
    ('cameraOff', 'camera-slash', 'No camera.'),
    ('photo', 'image', 'A photo.'),
    ('photos', 'images', 'Several photos, the gallery, an album.'),
    ('photoGone', 'image-broken', "A photo that isn't there."),
    ('video', 'video-camera', 'A video.'),
    ('videoOn', 'video-camera*', 'A video, on a picture.'),
    ('videoGone', 'video-camera-slash', "A video that isn't there."),
    ('play', 'play*', 'Play.'),
    ('pause', 'pause*', 'Pause.'),
    ('crop', 'crop', 'Crop.'),
    ('smaller', 'arrows-in-simple', 'Normal quality, a smaller file.'),
    ('hd', 'high-definition', 'High quality.'),
    ('save', 'download-simple', 'Save to the phone, download.'),
    ('share', 'share-network', 'Share outside the app.'),
    ('document', 'file', 'Any other file.'),
    ('documentText', 'file-text', 'A text document.'),
    ('documentPdf', 'file-pdf', 'A PDF.'),
    ('documentTable', 'table', 'A spreadsheet.'),
    ('documentSlides', 'presentation', 'Slides.'),
    ('documentZip', 'file-zip', 'A zip.'),
    ('documentPlain', 'file-txt', 'A plain text file.'),
    ('folder', 'folder-open', 'Documents.'),
    # People.
    ('group', 'users', 'A group.'),
    ('groupOn', 'users*', 'A group, very small.'),
    ('newGroup', 'users-three', 'New group.'),
    ('addPerson', 'user-plus', 'Add a friend; friend requests.'),
    ('removePerson', 'user-minus', 'Remove from the group.'),
    ('makeAdmin', 'user-circle-gear', 'Make admin.'),
    ('removeAdmin', 'user-circle-minus', 'Remove admin.'),
    ('friendCode', 'hash', 'Friend code, version number.'),
    ('scan', 'qr-code', 'Scan a code.'),
    ('mail', 'envelope-simple', 'Email.'),
    ('mailOpen', 'envelope-simple-open', 'Look in your mail.'),
    ('signOut', 'sign-out', 'Sign out; leave a group.'),
    # Safety. Key = recovery key, shield = security code, lock = locked.
    ('key', 'key', 'The recovery key.'),
    ('shield', 'shield', "A friend's security code."),
    ('lock', 'lock', "Locked, or can't be opened on this phone."),
    ('unlocked', 'lock-open', 'Unlocked.'),
    ('pinCode', 'password', 'The app lock PIN.'),
    ('fingerprint', 'fingerprint', 'Fingerprint or face.'),
    ('backspace', 'backspace', 'Remove the last digit.'),
    ('show', 'eye', 'Show what is typed.'),
    ('hide', 'eye-slash', 'Hide what is typed.'),
    ('policy', 'scroll', 'Privacy policy.'),
    # Backup and network.
    ('historyBackup', 'cloud-arrow-up', 'History backup.'),
    ('restore', 'cloud-arrow-down', 'Getting chats back.'),
    ('offline', 'cloud-slash', "Offline, paused, or couldn't load."),
    ('noInternet', 'wifi-slash', 'No internet.'),
    ('archive', 'archive', 'Opening the backup.'),
    # Looks.
    ('themeAuto', 'circle-half', "The phone's own theme."),
    ('themeLight', 'sun', 'Light theme.'),
    ('themeDark', 'moon', 'Dark theme.'),
    ('themeBlack', 'moon-stars*', 'Black theme.'),
    ('font', 'text-aa', 'App font.'),
    # Test builds only.
    ('bug', 'bug', 'Diagnostics.'),
    ('selfTest', 'flask', 'Self test.'),
]

# Optical centring (C24), in 1/1024 of the icon: a pointed shape's weight sits
# left of its box's middle. Phosphor's play is already shifted; send is not.
NUDGE = {'send': 30}

UPM = 1024
FIRST = 0xE000
ROOT = pathlib.Path(__file__).resolve().parents[2]


def svg(phosphor, name, style):
    f = phosphor / 'assets' / style / f'{name}-{style}.svg'
    path = pathops.Path()
    SVGPath(str(f)).draw(path.getPen())
    path.simplify(fix_winding=True)
    return path


def disappearing():
    """A timer whose right half breaks into dots, so it can't be read as the
    clock of a waiting message. Phosphor's bold line (24 of 256), round ends."""
    cx, cy, r, w = 128, 138, 84, 24
    at = lambda deg: (cx + r * math.cos(math.radians(deg)), cy + r * math.sin(math.radians(deg)))
    out = pathops.Path()

    def line(points, w=w):
        p = pathops.Path()
        pen = p.getPen()
        pen.moveTo(points[0])
        for q in points[1:]:
            pen.lineTo(q)
        pen.endPath()
        p.stroke(w, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 4)
        p.convertConicsToQuads()
        nonlocal out
        out = pathops.op(out, p, pathops.PathOp.UNION)

    line([at(90 + 3 * i) for i in range(61)])
    for deg in (-52, -18, 18, 52):
        x, y = at(deg)
        line([(x, y), (x + .01, y)], w=30)
    line([(cx, cy), (cx + 34, cy - 34)])
    line([(104, 16), (152, 16)])
    out.simplify(fix_winding=True)
    return out


def drawing(phosphor, name):
    if name is None:
        return disappearing()
    if not name.endswith('*'):
        return svg(phosphor, name, 'bold')
    name = name[:-1]
    # The filled drawings keep a thinner line outside the shape; the bold
    # outline on top keeps "on" as heavy as "off".
    fill = svg(phosphor, name, 'fill')
    if name in ('microphone', 'push-pin'):
        fill = pathops.op(fill, svg(phosphor, name, 'bold'), pathops.PathOp.UNION)
    return fill


def main():
    phosphor = pathlib.Path(sys.argv[1])
    k = UPM / 256
    glyphs, cmap = {'.notdef': TTGlyphPen(None).glyph()}, {}
    for i, (name, src, _) in enumerate(ICONS):
        pen = TTGlyphPen(None)
        path = drawing(phosphor, src)
        path.convertConicsToQuads()
        path.draw(TransformPen(Cu2QuPen(pen, 1.0, reverse_direction=False), (k, 0, 0, -k, NUDGE.get(name, 0), UPM)))
        glyphs[name] = pen.glyph()
        cmap[FIRST + i] = name
    fb = FontBuilder(UPM, isTTF=True)
    fb.setupGlyphOrder(list(glyphs))
    fb.setupCharacterMap(cmap)
    fb.setupGlyf(glyphs)
    table = fb.font['glyf']
    # The left bearing must be the drawing's own left edge, or it shifts.
    fb.setupHorizontalMetrics({g: (UPM, getattr(table[g], 'xMin', 0) or 0) for g in glyphs})
    fb.setupHorizontalHeader(ascent=UPM, descent=0)
    fb.setupNameTable({'familyName': 'KuchBhiIcons', 'styleName': 'Regular'})
    fb.setupOS2(sTypoAscender=UPM, sTypoDescender=0, usWinAscent=UPM, usWinDescent=0)
    fb.setupPost()
    fb.updateHead(created=0, modified=0)
    out = ROOT / 'assets/fonts/KuchBhiIcons/KuchBhiIcons.ttf'
    fb.save(out)

    dart = [
        "import 'package:flutter/widgets.dart';",
        '',
        '/// Every icon in the app, by what it means (round 2, C23). Made by',
        '/// `tool/icon_font/build.py`: change the list there, not this file.',
        '///',
        '/// `…On` is the filled version of the same drawing, for the "on" state.',
        'abstract final class AppIcons {',
        "  static const _family = 'KuchBhiIcons';",
    ]
    mirrored = {'back', 'chevronRight', 'reply', 'forward', 'send', 'signOut', 'openOutside'}
    for i, (name, _, note) in enumerate(ICONS):
        flip = ', matchTextDirection: true' if name in mirrored else ''
        dart += ['', f'  /// {note}', f'  static const {name} = IconData(0x{FIRST + i:x}, fontFamily: _family{flip});']
    (ROOT / 'lib/core/theme/app_icons.dart').write_text('\n'.join(dart) + '\n}\n')
    print(len(ICONS), 'icons,', out.stat().st_size, 'bytes')


main()
