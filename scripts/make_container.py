#!/usr/bin/env python3
"""Build the web-upgradable AES container from a sysupgrade TAR.

Container layout (RE'd from vendor U-Boot BL33 @ 0x46c18 / 0x472a0):
  plaintext header (head_size = 0x3c = 60):
    [0x00..0x0F] MD5(plain[0x10 : head_size + pack_size])
    [0x10]       u32 head_size = 60
    [0x14..0x23] product[16] = "mt7981" + NULs   (FID tag 0xa1)
    [0x24..0x33] model[16]    = "jin"    + NULs  (FID tag 0xa2)
    [0x34]       u32 pack_size = 24 + len(tar)
    [0x38]       u32 num_parts = 1
  part entry (24): u32 head=24 + char name[16]="firmware" + u32 data_size
  then the TAR bytes
AES-128-CBC, key=b"*jin--firwmware*", iv=0, zero padded to 16-byte boundary.

Usage:
  python3 make_container.py <input.tar> <output.img>
"""
import hashlib, os, struct, subprocess, sys

KEY = b"*jin--firwmware*"
HEAD_SIZE = 0x3c


def aes_cbc_encrypt(plain):
    p = subprocess.run(['openssl', 'enc', '-aes-128-cbc', '-K', KEY.hex(),
                        '-iv', '00' * 16, '-nopad'],
                       input=plain, capture_output=True, check=True)
    return p.stdout


def build(tar, out_path):
    part_hdr = struct.pack('<I', 24) + b'firmware'.ljust(16, b'\x00') + struct.pack('<I', len(tar))
    pack_size = len(part_hdr) + len(tar)

    hdr_rest = (struct.pack('<I', HEAD_SIZE)
                + b'mt7981'.ljust(16, b'\x00')
                + b'jin'.ljust(16, b'\x00')
                + struct.pack('<II', pack_size, 1))

    plain = b'\x00' * 16 + hdr_rest + part_hdr + tar
    md5 = hashlib.md5(plain[0x10:HEAD_SIZE + pack_size]).digest()
    plain = md5 + hdr_rest + part_hdr + tar

    pad = (-len(plain)) % 16
    enc = aes_cbc_encrypt(plain + b'\x00' * pad)
    open(out_path, 'wb').write(enc)
    return enc, pack_size, pad


def verify(enc_path, tar):
    dec = subprocess.check_output(['openssl', 'enc', '-d', '-aes-128-cbc', '-K', KEY.hex(),
                                   '-iv', '00' * 16, '-nopad', '-in', enc_path])
    head_size = struct.unpack_from('<I', dec, 0x10)[0]
    product = dec[0x14:0x24].rstrip(b'\x00')
    model = dec[0x24:0x34].rstrip(b'\x00')
    pack_sz = struct.unpack_from('<I', dec, 0x34)[0]
    n = struct.unpack_from('<I', dec, 0x38)[0]
    assert head_size + pack_sz <= len(dec), 'head+pack exceeds length'
    assert hashlib.md5(dec[0x10:head_size + pack_sz]).digest() == dec[:16], 'MD5 mismatch'
    assert product == b'mt7981' and model == b'jin', 'product/model mismatch'
    p = head_size
    for i in range(n):
        phs = struct.unpack_from('<I', dec, p)[0]
        name = dec[p + 4:p + 20].rstrip(b'\x00')
        dsz = struct.unpack_from('<I', dec, p + 0x14)[0]
        assert dec[p + phs:p + phs + dsz] == tar, 'part %d payload mismatch' % i
        print('  part[%d] name=%r head=%d data=%d' % (i, name, phs, dsz))
        p += phs + dsz
    print('SELF-CHECK PASSED')


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    tar = open(sys.argv[1], 'rb').read()
    enc, pack_size, pad = build(tar, sys.argv[2])
    print('%s: %d bytes  (tar=%d pack_size=%d pad=%d md5=%s)'
          % (sys.argv[2], len(enc), len(tar), pack_size, pad, hashlib.md5(enc).hexdigest()))
    verify(sys.argv[2], tar)


if __name__ == '__main__':
    main()
