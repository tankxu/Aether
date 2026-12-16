#!/usr/bin/env python3
"""从 Material Symbols（Rounded，Apache 2.0）下载图标，转成 VectorDrawable。
用法：python3 tools/fetch_icons.py   （在 Android/ 目录下运行）"""
import re, sys, urllib.request, pathlib

# 资源名 -> (图标名, 是否实心)
ICONS = {
    "back": ("arrow_back_ios_new", False), "forward": ("arrow_forward_ios", False),
    "more": ("more_horiz", False), "home": ("home", False), "add": ("add", False),
    "tabs": ("filter_none", False), "reload": ("refresh", False), "close": ("close", False),
    "search": ("search", False), "lock": ("lock", True), "incognito": ("eyeglasses", False),
    "history": ("history", False), "share": ("ios_share", False), "find": ("find_in_page", False),
    "star": ("star", False), "star_fill": ("star", True), "download": ("download", False),
    "settings": ("settings", False), "globe": ("language", False), "desktop": ("desktop_windows", False),
    "phone": ("smartphone", False), "app_link": ("open_in_new", False), "popup": ("library_add", False),
    "pip": ("picture_in_picture_alt", False), "exit_fs": ("close_fullscreen", False),
    "replay10": ("replay_10", False), "forward10": ("forward_10", False),
    "play": ("play_arrow", True), "pause": ("pause", True), "captions": ("closed_caption", False),
    "audio": ("graphic_eq", False), "speed": ("speed", False), "rotate": ("screen_rotation", False),
    "minus": ("remove", False), "check": ("check", False), "delete": ("delete", False),
    "person": ("person", True), "add_circle": ("add_circle", False), "edit": ("edit", False),
    "folder": ("folder", False), "copy": ("content_copy", False), "chevron_right": ("chevron_right", False),
    "chevron_left": ("chevron_left", False), "up": ("keyboard_arrow_up", False), "down": ("keyboard_arrow_down", False),
    "open_bg": ("tab_move", False), "file": ("draft", False), "video": ("movie", False),
    "manage": ("manage_accounts", False), "apps": ("apps", False), "shield": ("shield", False),
}

BASE = "https://raw.githubusercontent.com/google/material-design-icons/master/symbols/web/{n}/materialsymbolsrounded/{n}{f}_24px.svg"
out = pathlib.Path("app/src/main/res/drawable")
out.mkdir(parents=True, exist_ok=True)
for res, (name, fill) in ICONS.items():
    url = BASE.format(n=name, f="_fill1" if fill else "")
    svg = urllib.request.urlopen(url).read().decode()
    paths = re.findall(r'<path d="([^"]+)"', svg)
    if not paths:
        sys.exit(f"no path in {name}")
    body = "\n".join(f'        <path android:fillColor="@android:color/white" android:pathData="{d}"/>' for d in paths)
    (out / f"ic_{res}.xml").write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<!-- Material Symbols Rounded: {name} (Apache License 2.0) -->
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp" android:height="24dp"
    android:viewportWidth="960" android:viewportHeight="960">
    <group android:translateY="960">
{body}
    </group>
</vector>
''')
    print("ok", res)
