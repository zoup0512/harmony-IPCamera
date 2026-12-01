"""Compare selected ROIs in the 2026-11-25 Android reference and redacted HIP-AL00 captures.

python compare_screens.py <Android PNG directory> <redacted Harmony PNG directory> <new output directory>
Use --suite controls for the individual icon and expanded-state checks.
Use --suite viewer-chrome with the supplemental Harmony idle capture directory.
Pillow only. Never reads a device or writes the original captures.
"""
from pathlib import Path
from collections import Counter
import argparse
import hashlib
import json

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont, __version__ as pil_version

# Application bounds, in screenshot pixels, excluding status/navigation bars.
ANDROID = (1080, 2340, 72, 2268, 3.0)
HARMONY = (1100, 2380, 139, 2299, 2.9)
MASK_COLOR = (48, 52, 58)  # solid redaction used in these Harmony captures
PAGES = {
    'home': ('01-android-home-empty.png', '01-home.png'),
    'menu': ('02-android-home-fab-open.png', '02-home-fab.png'),
    'settings': ('03-android-settings.png', '03-settings.png'),
}
# page, name, horizontal and vertical anchors, then (x,y,w,h) in dp/vp.
# No per-image nudging: a real offset in glyphs or controls must remain visible.
ROIS = [
    ('home', 'Title', 'left', 'top', (6, 3, 122, 50)),
    ('home', 'Toolbar actions', 'right', 'top', (-108, 2, 108, 52)),
    ('home', 'Service label', 'center', 'bottom', (-94, -51, 188, 49)),
    ('home', 'Add button', 'right', 'bottom', (-77, -85, 68, 65)),
    ('menu', 'Expanded menu', 'right', 'bottom', (-213, -252, 208, 171)),
    ('settings', 'Settings header', 'left', 'top', (0, 0, 158, 56)),
]
CONTROLS = [
    ('home', 'Search icon', 'right', 'top', (-94, 14, 28, 28)),
    ('home', 'Settings icon', 'right', 'top', (-42, 14, 28, 28)),
    ('home', 'Service Wi-Fi icon', 'left', 'bottom', (8, -43, 36, 32)),
    ('home', 'Add glyph - collapsed', 'right', 'bottom', (-57, -67, 28, 28)),
    ('menu', 'Close glyph - menu open', 'right', 'bottom', (-57, -67, 28, 28)),
    ('menu', 'ONVIF action button', 'right', 'bottom', (-65, -245, 44, 44)),
    ('menu', 'IP action button', 'right', 'bottom', (-65, -191, 44, 44)),
    ('menu', 'QR action button', 'right', 'bottom', (-65, -137, 44, 44)),
    ('settings', 'Settings back icon', 'left', 'top', (6, 8, 40, 40)),
    ('settings', 'Settings title', 'left', 'top', (50, 8, 120, 40)),
]


def capture(path, geom):
    with Image.open(path) as src:
        if src.size != geom[:2]:
            raise ValueError(f'{path.name}: unexpected dimensions {src.size}; review anchors first')
        return src.convert('RGB')


def extract(image, geom, horizontal, vertical, rect, redact):
    width, _, top, bottom, scale = geom
    x, y, w, h = rect
    left = {'left': 0, 'center': width / 2, 'right': width}[horizontal] + x * scale
    upper = (top if vertical == 'top' else bottom) + y * scale
    box = (left, upper, left + w * scale, upper + h * scale)
    if not (0 <= left < box[2] <= width and top <= upper < box[3] <= bottom):
        raise ValueError(f'ROI outside app: {box}')
    out_size = (w * 3, h * 3)
    sampled = image.resize(out_size, Image.Resampling.BILINEAR, box=box)
    valid = Image.new('L', out_size, 255)
    if redact:
        # Remove the mask before scoring. One extra border pixel avoids blended edges.
        diff = ImageChops.difference(image, Image.new('RGB', image.size, MASK_COLOR))
        r, g, b = diff.split()
        non_mask = ImageChops.lighter(ImageChops.lighter(r, g), b).point(lambda n: 255 if n else 0)
        valid = non_mask.filter(ImageFilter.MinFilter(3)).resize(out_size, Image.Resampling.NEAREST, box=box)
    return sampled, valid, [round(a, 3) for a in box]


def compare(a, b, mask):
    rgb = ImageChops.difference(a, b)
    r, g, bl = rgb.split()
    error = ImageChops.lighter(ImageChops.lighter(r, g), bl)
    hist = error.histogram(mask=mask)
    n = sum(hist)
    if not n:
        raise ValueError('No comparable pixels')
    colors = [(30, 32, 36)] + [(76, 85, 96)] * 8 + [(239, 149, 19)] * 24 + [(249, 75, 100)] * 223
    heat = error.convert('P'); heat.putpalette([v for color in colors for v in color]); heat = heat.convert('RGB')
    heat.paste('#87A5CC', mask=ImageChops.invert(mask))
    return heat, {'valid_pixels': n, 'masked_pixels': a.width * a.height - n,
                  'exact_pct': round(100 * hist[0] / n, 2),
                  'max_channel_delta_gt_8_pct': round(100 * sum(hist[9:]) / n, 2),
                  'max_channel_delta_gt_32_pct': round(100 * sum(hist[33:]) / n, 2)}


def viewer_chrome(args, metrics_file, diff_file):
    # These captures differ in media state. Measure only common chrome; no pixel score.
    sources = [
        (args.android / '05-android-viewer-waiting-loopback.png', 'Android - waiting for first frame',
         ANDROID, 240, (5, 105, 142, 209)),
        (args.harmony / 'harmony-viewer-idle-no-connection.png', 'Harmony HIP-AL00 - idle, not connected',
         HARMONY, 301, (4, 170, 142, 274)),
    ]
    sheet = Image.new('RGB', (836, 262), '#17191D')
    draw = ImageDraw.Draw(sheet)
    title, label = ImageFont.load_default(size=22), ImageFont.load_default(size=15)
    draw.text((18, 12), 'Viewer | common toolbar only', font=title, fill='white')
    draw.text((18, 43), 'Different states. No whole-page pixel score.', font=label, fill='#CCCCCC')
    rows = []
    for (p, state, geom, end, box), label_y in zip(sources, (78, 173)):
        width, _, top, _, scale = geom
        im = capture(p, geom)
        bar = im.crop((0, top, width, end))
        preview_sample = (3, 450, 90, 550)
        x0, y0, x1, y1 = box
        px = im.load()
        ink = [(x, y) for y in range(y0, y1) for x in range(x0, x1) if min(px[x, y]) >= 140]
        left, upper = min(x for x, _ in ink), min(y for _, y in ink)
        right, lower = max(x for x, _ in ink) + 1, max(y for _, y in ink) + 1
        rows.append({'state': state, 'source': p.name, 'sha256': hashlib.sha256(p.read_bytes()).hexdigest(),
                     'image_size': im.size, 'px_per_logical_unit': scale,
                     'toolbar_y_half_open': [top, end], 'toolbar_height_logical': round((end-top)/scale, 2),
                     'toolbar_rgb_mode': Counter(bar.get_flattened_data()).most_common(1)[0][0],
                     'playback_background_sample': preview_sample,
                     'playback_rgb_mode': Counter(im.crop(preview_sample).get_flattened_data()).most_common(1)[0][0],
                     'back_glyph_sample': box, 'back_glyph_min_channel': 140,
                     'back_glyph_ink_box_half_open': [left, upper, right, lower],
                     'back_glyph_ink_size_logical': [round((right-left)/scale, 2), round((lower-upper)/scale, 2)]})
        # Same logical scale, actual logical widths; never stretch one to the other.
        band = bar.resize((round(width/scale), round((end-top)/scale)), Image.Resampling.LANCZOS)
        draw.text((18, label_y), state, font=label, fill='#EFAB48')
        sheet.paste(band, (411, label_y-6))
    metrics_file.write_text(json.dumps(rows, indent=2)+'\n', encoding='utf8')
    sheet.save(diff_file, optimize=True)
    for row in rows:
        print(row['state'], row['toolbar_height_logical'], row['toolbar_rgb_mode'], row['back_glyph_ink_size_logical'])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ('android', 'harmony', 'output'):
        p.add_argument(arg, type=Path)
    p.add_argument('--suite', choices=('overview', 'controls', 'viewer-chrome'), default='overview')
    args = p.parse_args()
    if args.suite == 'controls':
        cases, figures = CONTROLS, ('control-metrics.json', 'control-diff.png')
    elif args.suite == 'viewer-chrome':
        cases, figures = [], ('viewer-chrome.json', 'viewer-chrome.png')
    else:
        cases, figures = ROIS, ('metrics.json', 'roi-diff.png')
    metrics_file, diff_file = (args.output / name for name in figures)
    args.output.mkdir(parents=True, exist_ok=True)
    if metrics_file.exists() or diff_file.exists():
        raise SystemExit('Choose a new output directory; evidence is not overwritten.')
    if args.suite == 'viewer-chrome':
        viewer_chrome(args, metrics_file, diff_file)
        return
    sheet_rows, rows, hashes = [], [], {}
    for page, name, horizontal, vertical, rect in cases:
        android_file, harmony_file = PAGES[page]
        pair = []
        for root, filename, geom, redacted in [(args.android, android_file, ANDROID, False),
                                                (args.harmony, harmony_file, HARMONY, True)]:
            path = root / filename
            hashes[filename] = hashlib.sha256(path.read_bytes()).hexdigest()
            pair.append(extract(capture(path, geom), geom, horizontal, vertical, rect, redacted))
        (a, _, abox), (b, mask, bbox) = pair
        heat, stats = compare(a, b, mask)
        rows.append({'page': page, 'roi': name, 'anchor': [horizontal, vertical], 'logical_box': rect,
                     'android_px_box': abox, 'harmony_px_box': bbox, **stats})
        sheet_rows.append((name, a, b, heat))

    # Only the contact sheet is downscaled. All measurements above use 3 px/logical unit.
    cw, gap, margin = 322, 10, 18
    heights = [round(a.height * min(1, cw / a.width)) for _, a, _, _ in sheet_rows]
    sheet = Image.new('RGB', (cw*3 + gap*2 + margin*2, 100 + sum(h+38 for h in heights) + 24), '#17191D')
    draw = ImageDraw.Draw(sheet); title = ImageFont.load_default(size=22); label = ImageFont.load_default(size=15)
    draw.text((margin, 12), 'Android vs Harmony | density-normalized screenshot crops', fill='white', font=title)
    draw.text((margin, 46), 'Difference: dark=exact, gray=1..8, orange=9..32, pink=>32, blue=excluded. Metric: max absolute RGB-channel delta.', fill='#D0D4DB', font=label)
    for i,s in enumerate(('Android reference', 'Harmony HIP-AL00', 'Difference')):
        draw.text((margin+i*(cw+gap), 73),s,fill='#EFAB48',font=label)
    y = 100
    for (name,*images), h in zip(sheet_rows,heights):
        draw.text((margin,y),name,fill='white',font=label); y+=24
        for j,im in enumerate(images):
            small=im.copy(); small.thumbnail((cw,h),Image.Resampling.LANCZOS if j<2 else Image.Resampling.NEAREST)
            sheet.paste(small,(margin+j*(cw+gap),y))
        y+=h+14
    sheet.save(diff_file, optimize=True)
    result = {'pillow_version': pil_version, 'source_sha256': hashes, 'android_geometry': ANDROID,
              'harmony_geometry': HARMONY, 'samples_per_dp_or_vp': 3, 'resampling': 'bilinear', 'rois': rows}
    metrics_file.write_text(json.dumps(result, indent=2)+'\n', encoding='utf8')
    for row in rows: print(row['roi'], row['valid_pixels'], row['masked_pixels'], row['exact_pct'], row['max_channel_delta_gt_8_pct'], row['max_channel_delta_gt_32_pct'])


if __name__ == '__main__':
    main()
