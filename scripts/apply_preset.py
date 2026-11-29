#!/usr/bin/env python3
"""Overlay a preset tree onto an unpacked squashfs root.

Usage:
    python3 apply_preset.py <rootfs_dir> [preset_dir]

Applies, if present in preset_dir:
    etc/config/wireless      WiFi config (SSID / password / path)
    etc/config/network       network config (LAN / WAN)
    etc/shadow               used as the base for /etc/shadow
    authorized_keys          installed as /etc/dropbear/authorized_keys
    etc/dropbear/authorized_keys

root's password is always cleared to empty (desired default). Any other file
under preset_dir is copied verbatim into the root tree.
"""
import os, shutil, sys


def clear_root_password(shadow_path):
    lines = open(shadow_path).read().splitlines()
    out = []
    for ln in lines:
        if ln.startswith('root:'):
            parts = ln.split(':', 2)
            tail = parts[2] if len(parts) > 2 else '0:99999:7:::'
            ln = 'root::' + tail
        out.append(ln)
    open(shadow_path, 'w').write('\n'.join(out) + '\n')
    os.chmod(shadow_path, 0o600)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = sys.argv[1]
    preset = sys.argv[2] if len(sys.argv) > 2 else os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'preset')

    if not os.path.isdir(root):
        sys.exit('rootfs dir not found: %s' % root)

    handled = set()

    for name in ('wireless', 'network'):
        src = os.path.join(preset, 'etc', 'config', name)
        if os.path.isfile(src):
            dst_dir = os.path.join(root, 'etc', 'config')
            os.makedirs(dst_dir, exist_ok=True)
            shutil.copyfile(src, os.path.join(dst_dir, name))
            os.chmod(os.path.join(dst_dir, name), 0o644)
            handled.add(os.path.join('etc', 'config', name))
            print('wrote etc/config/%s' % name)

    for cand in (os.path.join(preset, 'authorized_keys'),
                 os.path.join(preset, 'etc', 'dropbear', 'authorized_keys')):
        if os.path.isfile(cand):
            ddir = os.path.join(root, 'etc', 'dropbear')
            os.makedirs(ddir, exist_ok=True)
            shutil.copyfile(cand, os.path.join(ddir, 'authorized_keys'))
            os.chmod(os.path.join(ddir, 'authorized_keys'), 0o600)
            handled.add(os.path.join('etc', 'dropbear', 'authorized_keys'))
            handled.add('authorized_keys')
            print('installed /etc/dropbear/authorized_keys')
            break

    pshadow = os.path.join(preset, 'etc', 'shadow')
    shadow = os.path.join(root, 'etc', 'shadow')
    if os.path.isfile(pshadow):
        shutil.copyfile(pshadow, shadow)
    handled.add(os.path.join('etc', 'shadow'))
    clear_root_password(shadow)
    print('root password cleared (empty)')

    # copy everything else
    for rootdir, _dirs, files in os.walk(preset):
        rel = os.path.relpath(rootdir, preset)
        for name in files:
            relf = os.path.normpath(os.path.join(rel, name))
            if relf in handled:
                continue
            d = os.path.join(root, relf)
            os.makedirs(os.path.dirname(d), exist_ok=True)
            shutil.copyfile(os.path.join(rootdir, name), d)
            print('copied %s' % relf)


if __name__ == '__main__':
    main()
