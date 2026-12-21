# -*- coding: utf-8 -*-
"""The region of each subtitle track of a Matroska file (pt-BR, pt-PT), read from the file itself.

A Matroska track has two language fields: Language ("por") and LanguageIETF ("pt-BR"). Kodi 21 reads only the first
(its ffmpeg 6 does not know the second), so two unnamed Portuguese tracks look the same to it. This reads the second
from the track list, near the start of the file: it jumps from element to element and never reads the video.
Read-only, and it gives up (MkvError) on anything unexpected. No Kodi imports, so it can be tested.
"""
import time

EBML, SEGMENT, TRACKS, CLUSTER = 0x1A45DFA3, 0x18538067, 0x1654AE6B, 0x1F43B675
TRACK, TRACK_TYPE, LANGUAGE_IETF = 0xAE, 0x83, 0x22B59D
SUBTITLE = 17                    # value of TRACK_TYPE
BLOCK = 32 * 1024                # bytes per read
MAX_TRACKS_SIZE = 2 * 1024 * 1024
MAX_ELEMENTS = 200               # elements looked at before the track list
TIME_LIMIT = 2.0                 # seconds for the whole file, checked between reads


class MkvError(Exception):
    pass


class _Reader:
    """Small reads at any position, on top of read(position, count)."""

    def __init__(self, read):
        self._read, self._start, self._data = read, 0, b''
        self._limit = time.monotonic() + TIME_LIMIT

    def get(self, pos, count):
        """Up to `count` bytes at `pos` (fewer at the end of the file)."""
        at = pos - self._start
        if at < 0 or at + count > len(self._data):
            if time.monotonic() > self._limit:
                raise MkvError('took too long')
            self._start, self._data = pos, bytes(self._read(pos, max(count, BLOCK)))
            at = 0
        return self._data[at:at + count]


def _number(data, pos, keep_marker):
    """An EBML variable-length number: (value, position after it). The value is None when all its bits are 1
    (a size not known in advance)."""
    if pos >= len(data) or not data[pos]:
        raise MkvError('not valid Matroska')
    length = 9 - data[pos].bit_length()
    raw = data[pos:pos + length]
    if len(raw) < length:
        raise MkvError('cut short')
    value = int.from_bytes(raw, 'big')
    if not keep_marker:
        value &= (1 << (7 * length)) - 1
        if value == (1 << (7 * length)) - 1:
            value = None
    return value, pos + length


def _header(data, pos=0):
    """(id, size, position of the content) of the element at `pos`."""
    ident, pos = _number(data, pos, True)
    size, pos = _number(data, pos, False)
    return ident, size, pos


def _children(data):
    pos = 0
    while pos < len(data):
        ident, size, pos = _header(data, pos)
        if size is None or pos + size > len(data):
            raise MkvError('cut short')
        yield ident, data[pos:pos + size]
        pos += size


def subtitle_regions(read):
    """The LanguageIETF of each subtitle track, in file order ('' when a track has none).
    `read(position, count)` returns bytes of the file."""
    reader = _Reader(read)
    ident, size, start = _header(reader.get(0, 12))
    if ident != EBML or size is None:
        raise MkvError('not Matroska')
    pos = start + size
    ident, _, start = _header(reader.get(pos, 12))
    if ident != SEGMENT:
        raise MkvError('not Matroska')
    pos += start
    for _ in range(MAX_ELEMENTS):
        ident, size, start = _header(reader.get(pos, 12))
        if ident == CLUSTER or size is None:
            break                # the video starts: the track list is not before it
        if ident == TRACKS:
            if size > MAX_TRACKS_SIZE:
                raise MkvError('track list too big')
            data = reader.get(pos + start, size)
            if len(data) < size:
                raise MkvError('cut short')
            return _regions(data)
        pos += start + size
    raise MkvError('no track list before the video')


def _regions(data):
    regions = []
    for ident, track in _children(data):
        if ident != TRACK:
            continue
        kind, region = None, ''
        for field, value in _children(track):
            if field == TRACK_TYPE:
                kind = int.from_bytes(value, 'big')
            elif field == LANGUAGE_IETF:
                region = value.rstrip(b'\0').decode('ascii', 'replace')
        if kind == SUBTITLE:
            regions.append(region)
    return regions
