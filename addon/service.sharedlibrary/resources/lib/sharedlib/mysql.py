# -*- coding: utf-8 -*-
"""Minimal MySQL/MariaDB client (pure Python, no dependencies).

Kodi does not ship a MySQL driver for Python add-ons, so this implements just
what the add-on needs: mysql_native_password auth, COM_QUERY, text result sets
and multiple results (for CALL).
"""
import hashlib
import socket
import struct

CLIENT_LONG_PASSWORD = 0x00000001
CLIENT_LONG_FLAG = 0x00000004
CLIENT_CONNECT_WITH_DB = 0x00000008
CLIENT_PROTOCOL_41 = 0x00000200
CLIENT_TRANSACTIONS = 0x00002000
CLIENT_SECURE_CONNECTION = 0x00008000
CLIENT_MULTI_RESULTS = 0x00020000
CLIENT_PLUGIN_AUTH = 0x00080000

SERVER_MORE_RESULTS_EXISTS = 0x0008
CHARSET_UTF8MB4 = 45
NATIVE_PLUGIN = 'mysql_native_password'


class MySQLError(Exception):
    def __init__(self, code, msg, sqlstate=''):
        Exception.__init__(self, '(%s) %s' % (code, msg))
        self.code = code
        self.msg = msg
        self.sqlstate = sqlstate


def scramble_native(password, salt):
    if not password:
        return b''
    p1 = hashlib.sha1(password.encode('utf-8')).digest()
    p2 = hashlib.sha1(p1).digest()
    p3 = hashlib.sha1(salt + p2).digest()
    return bytes(a ^ b for a, b in zip(p1, p3))


def _lenenc_int(data, pos):
    b = data[pos]
    if b < 0xfb:
        return b, pos + 1
    if b == 0xfb:
        return None, pos + 1
    if b == 0xfc:
        return struct.unpack_from('<H', data, pos + 1)[0], pos + 3
    if b == 0xfd:
        return int.from_bytes(data[pos + 1:pos + 4], 'little'), pos + 4
    return struct.unpack_from('<Q', data, pos + 1)[0], pos + 9


def _lenenc_str(data, pos):
    n, pos = _lenenc_int(data, pos)
    if n is None:
        return None, pos
    return data[pos:pos + n], pos + n


def escape(value):
    if value is None:
        return 'NULL'
    if isinstance(value, bool):
        return '1' if value else '0'
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return repr(value)
    if isinstance(value, bytes):
        value = value.decode('utf-8', 'replace')
    s = str(value)
    s = (s.replace('\\', '\\\\').replace("'", "\\'").replace('"', '\\"')
         .replace('\0', '\\0').replace('\n', '\\n').replace('\r', '\\r').replace('\x1a', '\\Z'))
    return "'" + s + "'"


def quote_ident(name):
    return '`' + str(name).replace('`', '``') + '`'


def format_query(sql, params=None):
    """Replaces each %s with an escaped value. Use %% for a literal percent when params are given."""
    if params is None:
        return sql
    return sql % tuple(escape(p) for p in params)


class Connection(object):
    def __init__(self, host, port=3306, user='', password='', database=None, timeout=8.0):
        self.server_version = ''
        self.affected_rows = 0
        self._seq = 0
        self._sock = socket.create_connection((host, int(port)), timeout)
        self._sock.settimeout(max(timeout, 30.0))
        try:
            self._handshake(user, password, database)
        except Exception:
            self._close_socket()
            raise

    # -- context manager -------------------------------------------------
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False

    # -- low level -------------------------------------------------------
    def _recv_exact(self, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = self._sock.recv(n - len(buf))
            if not chunk:
                raise MySQLError(2013, 'Lost connection to the server')
            buf += chunk
        return bytes(buf)

    def _read_packet(self):
        payload = b''
        while True:
            hdr = self._recv_exact(4)
            length = hdr[0] | (hdr[1] << 8) | (hdr[2] << 16)
            self._seq = (hdr[3] + 1) & 0xff
            payload += self._recv_exact(length)
            if length < 0xffffff:
                return payload

    def _write_packet(self, payload):
        while True:
            chunk, payload = payload[:0xffffff], payload[0xffffff:]
            hdr = struct.pack('<I', len(chunk))[:3] + bytes([self._seq])
            self._sock.sendall(hdr + chunk)
            self._seq = (self._seq + 1) & 0xff
            if len(chunk) < 0xffffff:
                return

    @staticmethod
    def _error(pkt):
        code = struct.unpack_from('<H', pkt, 1)[0]
        if pkt[3:4] == b'#':
            return MySQLError(code, pkt[9:].decode('utf-8', 'replace'), pkt[4:9].decode('ascii', 'replace'))
        return MySQLError(code, pkt[3:].decode('utf-8', 'replace'))

    def _handshake(self, user, password, database):
        pkt = self._read_packet()
        if pkt[0] == 0xff:
            raise self._error(pkt)
        if pkt[0] != 10:
            raise MySQLError(2000, 'Unsupported server protocol: %d' % pkt[0])
        pos = 1
        end = pkt.index(b'\0', pos)
        self.server_version = pkt[pos:end].decode('utf-8', 'replace')
        pos = end + 1 + 4                      # connection id
        salt = pkt[pos:pos + 8]
        pos += 9                               # salt part 1 + filler
        caps = struct.unpack_from('<H', pkt, pos)[0]
        pos += 2
        plugin = NATIVE_PLUGIN
        if len(pkt) > pos:
            pos += 1 + 2                       # charset + status flags
            caps |= struct.unpack_from('<H', pkt, pos)[0] << 16
            pos += 2
            auth_len = pkt[pos]
            pos += 1 + 10                      # auth data length + reserved
            if caps & CLIENT_SECURE_CONNECTION:
                n = max(13, auth_len - 8)
                salt += pkt[pos:pos + n][:12]
                pos += n
            if caps & CLIENT_PLUGIN_AUTH:
                end = pkt.find(b'\0', pos)
                plugin = pkt[pos:end if end >= 0 else len(pkt)].decode('ascii', 'replace') or NATIVE_PLUGIN

        flags = (CLIENT_LONG_PASSWORD | CLIENT_LONG_FLAG | CLIENT_PROTOCOL_41 | CLIENT_TRANSACTIONS |
                 CLIENT_SECURE_CONNECTION | CLIENT_MULTI_RESULTS | CLIENT_PLUGIN_AUTH)
        if database:
            flags |= CLIENT_CONNECT_WITH_DB
        auth = scramble_native(password, salt[:20]) if plugin == NATIVE_PLUGIN else b''
        resp = struct.pack('<IIB', flags, 16 * 1024 * 1024, CHARSET_UTF8MB4) + b'\0' * 23
        resp += user.encode('utf-8') + b'\0' + bytes([len(auth)]) + auth
        if database:
            resp += database.encode('utf-8') + b'\0'
        resp += NATIVE_PLUGIN.encode('ascii') + b'\0'
        self._write_packet(resp)

        pkt = self._read_packet()
        if pkt[0] == 0xfe:                     # auth switch request
            end = pkt.find(b'\0', 1)
            if end < 0:
                end = len(pkt)
            plugin = pkt[1:end].decode('ascii', 'replace')
            if plugin != NATIVE_PLUGIN:
                raise MySQLError(2059, 'Unsupported authentication method: %s' % plugin)
            new_salt = pkt[end + 1:]
            if new_salt.endswith(b'\0'):
                new_salt = new_salt[:-1]
            self._write_packet(scramble_native(password, new_salt[:20]))
            pkt = self._read_packet()
        if pkt[0] == 0xff:
            raise self._error(pkt)
        if pkt[0] != 0x00:
            raise MySQLError(2000, 'Unexpected reply during authentication')

    def _read_result(self):
        pkt = self._read_packet()
        first = pkt[0]
        if first == 0x00:
            affected, pos = _lenenc_int(pkt, 1)
            _, pos = _lenenc_int(pkt, pos)     # last insert id
            status = struct.unpack_from('<H', pkt, pos)[0]
            return None, None, status, affected or 0
        if first == 0xff:
            raise self._error(pkt)
        if first == 0xfb:
            raise MySQLError(2000, 'LOAD DATA LOCAL is not supported')
        ncols, _ = _lenenc_int(pkt, 0)
        cols = []
        for _ in range(ncols):
            c = self._read_packet()
            pos = 0
            for _ in range(4):                 # catalog, schema, table, org_table
                _, pos = _lenenc_str(c, pos)
            name, pos = _lenenc_str(c, pos)
            cols.append(name.decode('utf-8', 'replace'))
        self._read_packet()                    # EOF after column definitions
        rows = []
        while True:
            p = self._read_packet()
            if p[0] == 0xfe and len(p) < 9:    # EOF
                status = struct.unpack_from('<H', p, 3)[0] if len(p) >= 5 else 0
                return cols, rows, status, 0
            if p[0] == 0xff:
                raise self._error(p)
            pos = 0
            row = []
            for _ in range(ncols):
                v, pos = _lenenc_str(p, pos)
                row.append(None if v is None else v.decode('utf-8', 'replace'))
            rows.append(row)

    # -- public API ------------------------------------------------------
    def query(self, sql, params=None):
        """Runs one statement. Returns the first result set as a list of dicts ([] if none)."""
        sql = format_query(sql, params)
        self._seq = 0
        self._write_packet(b'\x03' + sql.encode('utf-8'))
        first = None
        affected = 0
        while True:
            cols, rows, status, aff = self._read_result()
            affected += aff
            if cols is not None and first is None:
                first = [dict(zip(cols, r)) for r in rows]
            if not status & SERVER_MORE_RESULTS_EXISTS:
                break
        self.affected_rows = affected
        return first if first is not None else []

    def scalar(self, sql, params=None):
        rows = self.query(sql, params)
        if not rows:
            return None
        return list(rows[0].values())[0]

    def _close_socket(self):
        try:
            self._sock.close()
        except Exception:
            pass

    def close(self):
        if self._sock is None:
            return
        try:
            self._seq = 0
            self._write_packet(b'\x01')        # COM_QUIT
        except Exception:
            pass
        self._close_socket()
        self._sock = None
