#!/usr/bin/env python3
"""Writes the test files in Tests/RpmsgReaderTests/Resources.

The files are built the way [MS-OXORMMS] describes: a compound file ([MS-CFB]) holding a \\x06DataSpaces storage with
the licence and a \\x09DRMContent stream, compressed with zlib in 4096-byte blocks with a 12-byte header each, after
an 8-byte prefix. The block layout matches a real file, which is one zlib stream flushed at the end of each block and
never finished. Files with each block compressed on its own are made too. The licence follows the
publishing licence template in [MS-RMPR] 2.2.9.7. The encrypted content is random bytes.

Run it from the package's folder: python3 Scripts/make-test-data.py
"""

import os
import struct
import zlib

RESOURCES = os.path.join("Tests", "RpmsgReaderTests", "Resources")

# MARK: - Compound files

SECTOR = 512
MINI_SECTOR = 64
CUTOFF = 4096
FREESECT = 0xFFFFFFFF
ENDOFCHAIN = 0xFFFFFFFE
FATSECT = 0xFFFFFFFD
NOSTREAM = 0xFFFFFFFF


class Entry:
    def __init__(self, name, data=None, children=None):
        self.name = name
        self.data = data
        self.children = children or []
        self.left = self.right = self.child = NOSTREAM
        self.color = 1
        self.start = ENDOFCHAIN
        self.size = 0

    @property
    def is_stream(self):
        return self.data is not None


def write_compound_file(children):
    """A version 3 compound file with these streams and storages under the root storage."""
    root = Entry("Root Entry", children=children)
    entries = []

    def flatten(entry):
        entry.id = len(entries)
        entries.append(entry)
        for child in entry.children:
            flatten(child)

    flatten(root)

    # Each storage's children form a balanced tree, ordered by name length and then by upper-case name. Nodes on a
    # last level that isn't full are red, so every path from the top has the same number of black nodes.
    def build_tree(storage):
        ordered = sorted(storage.children, key=lambda e: (len(e.name), e.name.upper()))
        count = len(ordered)
        full_levels = (count + 1).bit_length() - 1

        def build(low, high, depth):
            if low > high:
                return NOSTREAM
            middle = (low + high) // 2
            node = ordered[middle]
            node.left = build(low, middle - 1, depth + 1)
            node.right = build(middle + 1, high, depth + 1)
            node.color = 0 if depth >= full_levels else 1
            return node.id

        storage.child = build(0, count - 1, 0)
        for child in storage.children:
            if not child.is_stream:
                build_tree(child)

    build_tree(root)

    # Small streams go in the mini stream, the others in sectors of their own.
    mini_stream = bytearray()
    mini_fat = []
    for entry in entries:
        if entry.is_stream and 0 < len(entry.data) < CUTOFF:
            first = len(mini_stream) // MINI_SECTOR
            count = (len(entry.data) + MINI_SECTOR - 1) // MINI_SECTOR
            mini_stream += entry.data.ljust(count * MINI_SECTOR, b"\0")
            mini_fat += [first + i + 1 for i in range(count - 1)] + [ENDOFCHAIN]
            entry.start, entry.size = first, len(entry.data)

    sectors = []
    fat = []

    def allocate(data):
        if not data:
            return ENDOFCHAIN
        first = len(sectors)
        count = (len(data) + SECTOR - 1) // SECTOR
        for i in range(count):
            sectors.append(bytes(data[i * SECTOR:(i + 1) * SECTOR]).ljust(SECTOR, b"\0"))
        fat.extend([first + i + 1 for i in range(count - 1)] + [ENDOFCHAIN])
        return first

    for entry in entries:
        if entry.is_stream and len(entry.data) >= CUTOFF:
            entry.start, entry.size = allocate(entry.data), len(entry.data)
    root.start = allocate(mini_stream)
    root.size = len(mini_stream)
    mini_fat_bytes = struct.pack("<%dI" % len(mini_fat), *mini_fat)
    mini_fat_bytes += struct.pack("<I", FREESECT) * ((-len(mini_fat)) % (SECTOR // 4))
    first_mini_fat = allocate(mini_fat_bytes) if mini_fat else ENDOFCHAIN
    mini_fat_sectors = len(mini_fat_bytes) // SECTOR if mini_fat else 0

    directory = bytearray()
    for entry in entries:
        name = entry.name.encode("utf-16-le") + b"\0\0"
        kind = 5 if entry is root else (2 if entry.is_stream else 1)
        directory += struct.pack("<64sHBBIII16sIQQIQ", name, len(name), kind, entry.color, entry.left, entry.right,
                                 entry.child, b"\0" * 16, 0, 0, 0, entry.start, entry.size)
    while len(directory) % SECTOR:
        directory += struct.pack("<64sHBBIII16sIQQIQ", b"", 0, 0, 0, NOSTREAM, NOSTREAM, NOSTREAM, b"\0" * 16, 0,
                                 0, 0, 0, 0)
    first_directory = allocate(directory)

    # The FAT covers every sector, including its own.
    fat_count = 1
    while fat_count * (SECTOR // 4) < len(sectors) + fat_count:
        fat_count += 1
    fat_sectors = list(range(len(sectors), len(sectors) + fat_count))
    fat += [FATSECT] * fat_count
    fat += [FREESECT] * (fat_count * (SECTOR // 4) - len(fat))
    fat_bytes = struct.pack("<%dI" % len(fat), *fat)
    assert fat_count <= 109
    difat = fat_sectors + [FREESECT] * (109 - fat_count)

    header = struct.pack("<8s16sHHHHH6sIIIIIIIII109I", bytes.fromhex("D0CF11E0A1B11AE1"), b"\0" * 16, 0x3E, 3,
                         0xFFFE, 9, 6, b"\0" * 6, 0, fat_count, first_directory, 0, CUTOFF, first_mini_fat,
                         mini_fat_sectors, ENDOFCHAIN, 0, *difat)
    assert len(header) == SECTOR
    return header + b"".join(sectors) + fat_bytes


# MARK: - Data spaces ([MS-OFFCRYPTO] 2.1)

def unicode_lp_p4(text):
    data = text.encode("utf-16-le")
    return struct.pack("<I", len(data)) + data + b"\0" * ((-len(data)) % 4)


def utf8_lp_p4(data):
    return struct.pack("<I", len(data)) + data + b"\0" * ((-len(data)) % 4)


def transform_info(license_bytes):
    """The \\x06Primary stream: a TransformInfoHeader, an ExtensibilityHeader and the licence."""
    transform_id = unicode_lp_p4("{C73DFACD-061F-43B0-8B64-0C620D2A8B50}")
    header = struct.pack("<II", 8 + len(transform_id), 1) + transform_id
    header += unicode_lp_p4("Microsoft.Metadata.DRMTransform") + struct.pack("<HHHHHH", 1, 0, 1, 0, 1, 0)
    return header + struct.pack("<I", 4) + utf8_lp_p4(license_bytes)


def data_space_map():
    reference = unicode_lp_p4("\x09DRMContent")
    entry = struct.pack("<I", 1) + struct.pack("<I", 0) + reference + unicode_lp_p4("\x09DRMDataSpace")
    entry = struct.pack("<I", 4 + len(entry)) + entry
    return struct.pack("<II", 8, 1) + entry


def version_stream():
    return unicode_lp_p4("Microsoft.Container.DataSpaces") + struct.pack("<HHHHHH", 1, 0, 1, 0, 1, 0)


# MARK: - Licences ([MS-RMPR] 2.2.9.7)

class Random:
    """A small linear congruential generator, so the files are the same each time."""

    def __init__(self, seed):
        self.state = seed

    def bytes(self, count):
        out = bytearray()
        for _ in range(count):
            self.state = (self.state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
            out.append(self.state >> 56)
        return bytes(out)

    def base64(self, count):
        import base64
        return base64.b64encode(self.bytes(count)).decode("ascii")


def publishing_license(random, crlf=False):
    newline = "\r\n" if crlf else "\n"
    lines = [
        '<XrML version="1.2" xmlns="">',
        '  <BODY type="Microsoft Rights Label" version="3.0">',
        '    <ISSUEDTIME>2026-11-03T14:05</ISSUEDTIME>',
        '    <DESCRIPTOR>',
        '      <OBJECT>',
        '        <ID type="MS-GUID">{3B2E7D41-5A0C-4C1E-9F27-6D8A1B4C9E02}</ID>',
        '        <NAME>LCID 1033:NAME Example - Confidential:DESCRIPTION Recipients can read this message but can&apos;t '
        'forward, print or copy it.;LCID 1036:NAME Exemple - Confidentiel:DESCRIPTION Les destinataires peuvent lire '
        'ce message.;</NAME>',
        '      </OBJECT>',
        '    </DESCRIPTOR>',
        '    <ISSUER>',
        '      <OBJECT type="Group-Identity">',
        '        <ID type="Windows">S-1-5-21-2127521184-1604012920-1887927527-1118</ID>',
        '        <NAME>alice@example.com</NAME>',
        '      </OBJECT>',
        '      <PUBLICKEY>',
        '        <ALGORITHM>RSA</ALGORITHM>',
        '        <PARAMETER name="public-exponent"><VALUE encoding="integer32">65537</VALUE></PARAMETER>',
        '        <PARAMETER name="modulus"><VALUE encoding="base64" size="1024">%s</VALUE></PARAMETER>'
        % random.base64(128),
        '      </PUBLICKEY>',
        '      <SECURITYLEVEL name="SDK" value="6.1.7600.16385" />',
        '    </ISSUER>',
        '    <DISTRIBUTIONPOINT>',
        '      <OBJECT type="License-Acquisition-URL">',
        '        <ID type="MS-GUID">{0F45FD50-383B-43EE-90A4-ED013CD0CFE5}</ID>',
        '        <NAME>DRM Server Cluster</NAME>',
        '        <ADDRESS type="URL">https://rms.example.com/_wmcs/licensing</ADDRESS>',
        '      </OBJECT>',
        '    </DISTRIBUTIONPOINT>',
        '    <DISTRIBUTIONPOINT>',
        '      <OBJECT type="Extranet-License-Acquisition-URL">',
        '        <ID type="MS-GUID">{0F45FD50-383B-43EE-90A4-ED013CD0CFE5}</ID>',
        '        <NAME>DRM Server Cluster</NAME>',
        '        <ADDRESS type="URL">https://rms.example.net/_wmcs/licensing</ADDRESS>',
        '      </OBJECT>',
        '    </DISTRIBUTIONPOINT>',
        '    <ISSUEDPRINCIPALS>',
        '      <PRINCIPAL internal-id="1">',
        '        <OBJECT type="MS-DRM-Server">',
        '          <ID type="MS-GUID">{0F45FD50-383B-43EE-90A4-ED013CD0CFE5}</ID>',
        '          <ADDRESS type="URL">https://rms.example.com/_wmcs/licensing</ADDRESS>',
        '        </OBJECT>',
        '        <ENABLINGBITS type="sealed-key"><VALUE encoding="base64" size="1024">%s</VALUE></ENABLINGBITS>'
        % random.base64(128),
        '      </PRINCIPAL>',
        '    </ISSUEDPRINCIPALS>',
        '    <DISTRIBUTIONPOINT>',
        '      <OBJECT type="Referral-Info">',
        '        <ID type="MS-GUID">{1C2D3E4F-0000-4000-8000-000000000001}</ID>',
        '        <NAME>Alice Smith &amp; Co</NAME>',
        '        <ADDRESS type="email_alias">mailto:alice@example.com</ADDRESS>',
        '      </OBJECT>',
        '    </DISTRIBUTIONPOINT>',
        '    <WORK>',
        '      <OBJECT>',
        '        <ID type="MS-GUID">{09D39708-1B2A-4C3D-8E4F-5A6B7C8D9E0F}</ID>',
        '      </OBJECT>',
        '      <METADATA>',
        '        <OWNER>',
        '          <OBJECT>',
        '            <ID type="Windows" />',
        '            <NAME>alice@example.com</NAME>',
        '          </OBJECT>',
        '        </OWNER>',
        '      </METADATA>',
        '    </WORK>',
        '    <AUTHENTICATEDDATA id="Encrypted-Rights-Data">%s</AUTHENTICATEDDATA>' % random.base64(300),
        '  </BODY>',
        '  <SIGNATURE>',
        '    <ALGORITHM type="RSA PKCS#1-V1.5" />',
        '    <DIGEST><ALGORITHM type="SHA1" /><VALUE encoding="base64" size="160">%s</VALUE></DIGEST>'
        % random.base64(20),
        '    <VALUE encoding="base64" size="1024">%s</VALUE>' % random.base64(128),
        '  </SIGNATURE>',
        '</XrML>',
    ]
    return newline.join(lines)


def client_licensor_certificate(random):
    """A second XrML element, as a licence chain has after the publishing licence."""
    return ('<XrML version="1.2" xmlns="" purpose="Client-Licensor"><BODY type="Microsoft Client Licensor Certificate" '
            'version="3.0"><ISSUEDTIME>2026-10-01T09:00</ISSUEDTIME><ISSUER><OBJECT type="MS-DRM-Server"><ID '
            'type="MS-GUID">{0F45FD50-383B-43EE-90A4-ED013CD0CFE5}</ID><NAME>DRM Server Cluster</NAME></OBJECT>'
            '</ISSUER><!-- A comment --><![CDATA[<not an element>]]></BODY><SIGNATURE><VALUE encoding="base64">%s'
            '</VALUE></SIGNATURE></XrML>' % random.base64(64))


# MARK: - .rpmsg files

PREFIX = bytes.fromhex("76E80460C411E386")


def compress_blocks(data, raw_deflate=False, one_stream=False, finished=False):
    out = bytearray()
    if one_stream:
        # One zlib stream for the whole file, flushed at the end of each 4096 bytes and cut into blocks there. Real
        # files never finish the stream, so it has no final block and no checksum.
        compressor = zlib.compressobj(6)
        for start in range(0, len(data), 4096):
            block = data[start:start + 4096]
            last = start + 4096 >= len(data)
            compressed = compressor.compress(block) + compressor.flush(zlib.Z_FINISH if last and finished else zlib.Z_SYNC_FLUSH)
            out += struct.pack("<III", 0x0FA0, len(block), len(compressed)) + compressed
        return bytes(out)
    for start in range(0, len(data), 4096):
        block = data[start:start + 4096]
        if raw_deflate:
            compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
            compressed = compressor.compress(block) + compressor.flush()
        else:
            compressed = zlib.compress(block, 6)
        out += struct.pack("<III", 0x0FA0, len(block), len(compressed)) + compressed
    return bytes(out)


def rpmsg(license_text, content, raw_deflate=False, one_stream=False, finished=False,
          extra_storage_name="\x09DRMTransform"):
    license_bytes = license_text.encode("utf-8")
    plaintext_length = len(content) - 37
    drm_content = struct.pack("<Q", plaintext_length) + content
    container = write_compound_file([
        Entry("\x06DataSpaces", children=[
            Entry("Version", data=version_stream()),
            Entry("DataSpaceMap", data=data_space_map()),
            Entry("DataSpaceInfo", children=[Entry("\x09DRMDataSpace", data=struct.pack("<II", 8, 1) + unicode_lp_p4(extra_storage_name))]),
            Entry("TransformInfo", children=[
                Entry(extra_storage_name, children=[Entry("\x06Primary", data=transform_info(license_bytes))]),
            ]),
        ]),
        Entry("\x09DRMContent", data=drm_content),
    ])
    return container, PREFIX + compress_blocks(container, raw_deflate, one_stream, finished)


def main():
    os.makedirs(RESOURCES, exist_ok=True)
    random = Random(20261217)

    license_text = publishing_license(random) + client_licensor_certificate(random)
    content = random.bytes(16 * 1500)
    container, data = rpmsg(license_text, content)
    with open(os.path.join(RESOURCES, "protected.rpmsg"), "wb") as f:
        f.write(data)
    with open(os.path.join(RESOURCES, "protected.cfb"), "wb") as f:
        f.write(container)

    # The same file compressed as one zlib stream cut into blocks, as real files are, and once more with the stream
    # finished.
    for name, finished in [("one-stream.rpmsg", False), ("one-stream-finished.rpmsg", True)]:
        _, data = rpmsg(license_text, content, one_stream=True, finished=finished)
        with open(os.path.join(RESOURCES, name), "wb") as f:
            f.write(data)

    # A licence with an XML declaration, a byte order mark and CRLF line breaks, in blocks of raw deflate data, with
    # the transform's storage under another name.
    license_text = "﻿<?xml version=\"1.0\" encoding=\"utf-8\"?>\r\n" + publishing_license(random, crlf=True)
    _, data = rpmsg(license_text, random.bytes(16 * 4), raw_deflate=True, extra_storage_name="DRMTransform")
    with open(os.path.join(RESOURCES, "raw-deflate.rpmsg"), "wb") as f:
        f.write(data)

    # The value of PidNameRightsManagementLicense: zlib data holding a length in UTF-16 code units and the licence.
    license_utf16 = publishing_license(random).encode("utf-16-le")
    with open(os.path.join(RESOURCES, "license-property.bin"), "wb") as f:
        f.write(zlib.compress(struct.pack("<I", len(license_utf16) // 2) + license_utf16))


if __name__ == "__main__":
    main()
