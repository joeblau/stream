import pathlib
import struct
import zlib

root = pathlib.Path(__file__).resolve().parents[1] / 'com.joeblau.stream-studio.sdPlugin' / 'imgs'
root.mkdir(parents=True, exist_ok=True)

def png(size):
    rows = bytearray()
    for y in range(size):
        rows.append(0)
        for x in range(size):
            u, v = x / size, y / size
            color = (24, 44, 59, 255)
            # Original geometric studio icon: a monitor and play pointer.
            monitor = .17 <= u <= .83 and .20 <= v <= .69
            border = monitor and (u < .20 or u > .80 or v < .23 or v > .66)
            stand = .46 <= u <= .54 and .69 <= v <= .80 or .31 <= u <= .69 and .79 <= v <= .83
            play = .43 <= u <= .65 and abs(v - .445) <= (u - .43) * .75
            if border or stand: color = (237, 244, 250, 255)
            if play: color = (107, 226, 178, 255)
            rows.extend(color)
    def chunk(kind, data):
        return struct.pack('!I', len(data)) + kind + data + struct.pack('!I', zlib.crc32(kind + data) & 0xffffffff)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('!2I5B', size, size, 8, 6, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')

(root / 'plugin.png').write_bytes(png(256))
(root / 'plugin@2x.png').write_bytes(png(512))
for label, size in [('command', 20), ('command@2x', 40)]:
    (root / f'{label}.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 28 28"><rect x="3" y="4" width="22" height="16" rx="2" fill="none" stroke="#fff" stroke-width="2"/><path d="M12 9L18 12L12 15Z M14 20V24 M9 24H19" fill="#fff" stroke="#fff" stroke-width="2"/></svg>')
# Reduce Studio's camera lens mark to its knurled barrel, lens ring and core.
for label, size in [('category', 28), ('category@2x', 56)]:
    (root / f'{label}.svg').write_text(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 28 28">'
        '<g fill="none" stroke="white" stroke-width="2">'
        '<circle cx="14" cy="14" r="11" stroke-dasharray="4.5 1.26"/>'
        '<circle cx="14" cy="14" r="7.5"/></g>'
        '<circle cx="14" cy="14" r="3.5" fill="white"/></svg>')
for label, size in [('key',72),('key@2x',144)]:
    (root / f'{label}.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 144 144"><rect width="144" height="144" rx="16" fill="#182c3b"/><path d="M50 32L100 60L50 88Z" fill="#6be2b2"/></svg>')

# Use the same silhouette in the action list and on hardware keys.
import json
glyphs = json.loads((root.parents[1] / 'src/action-icons.json').read_text())
for name, path in glyphs.items():
    for suffix, size in [('', 20), ('@2x', 40)]:
        glyph = f'<path d="{path}" fill="none" stroke="white" stroke-width="1.8" stroke-linejoin="round" stroke-linecap="round"/>'
        (root / f'action-{name}{suffix}.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 24 24">{glyph}</svg>')
    for suffix, size in [('', 72), ('@2x', 144)]:
        (root / f'key-{name}{suffix}.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 72 72"><rect width="72" height="72" fill="black"/><g transform="translate(18 10) scale(1.5)">{glyph}</g></svg>')
