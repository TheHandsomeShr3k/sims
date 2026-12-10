"""Bounded classic arm64 Mach-O dependency deduplication, preserving bind offsets.

Reject unsupported ordinal representations rather than guessing. All mutations
are in load commands or classic dyld/symbol metadata; executable/data sections
and lazy-bind entry byte offsets must remain identical.
"""
import hashlib
import struct

LOADS = {0xC, 0x80000018, 0x8000001F, 0x80000023, 0x20}


def commands(data):
    assert data[:4] == b'\xcf\xfa\xed\xfe'
    assert struct.unpack_from('<I', data, 4)[0] == 0x100000C
    count, size = struct.unpack_from('<II', data, 16)
    pos = 32
    result = []
    for _ in range(count):
        cmd, length = struct.unpack_from('<II', data, pos)
        assert length >= 8 and length % 8 == 0 and pos + length <= 32 + size
        result.append((cmd, pos, length))
        pos += length
    assert pos == 32 + size
    return result


def dependency(data, pos, size):
    start = struct.unpack_from('<I', data, pos + 8)[0]
    assert 24 <= start < size
    return bytes(data[pos + start:pos + size]).split(b'\0', 1)[0].decode()


def uleb(data, pos, end):
    start, value, shift = pos, 0, 0
    while True:
        assert pos < end and shift < 64
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        if not byte & 128:
            return value, pos, start
        shift += 7


def write_uleb_fixed(data, start, end, value):
    assert value >= 0
    width = end - start
    assert value < (1 << (7 * width))
    for i in range(width):
        data[start + i] = (value & 127) | (128 if i + 1 < width else 0)
        value >>= 7
    assert value == 0


def remap_bind(data, offset, size, mapping):
    pos, end, edits = offset, offset + size, []
    assert end <= len(data)
    while pos < end:
        at = pos
        byte = data[pos]
        pos += 1
        op, immediate = byte & 0xF0, byte & 15
        if op == 0x10:
            assert immediate in mapping
            value = mapping[immediate]
            assert 0 <= value < 16
            data[at] = op | value
            edits.append((at, immediate, value))
        elif op == 0x20:
            old, pos, start = uleb(data, pos, end)
            assert old in mapping
            value = mapping[old]
            write_uleb_fixed(data, start, pos, value)
            edits.append((start, old, value))
        elif op == 0x40:
            while pos < end and data[pos] != 0:
                pos += 1
            assert pos < end
            pos += 1
        elif op in (0x60, 0x70, 0x80, 0xA0):
            # SLEB addend has the same termination rule; value is not changed.
            _, pos, _ = uleb(data, pos, end)
        elif op == 0xC0:
            _, pos, _ = uleb(data, pos, end)
            _, pos, _ = uleb(data, pos, end)
        elif op in (0x00, 0x30, 0x50, 0x90, 0xB0):
            pass
        else:
            raise ValueError(f'Unsupported bind opcode {byte:#x} at {at:#x}')
    return edits


def remap_exports(data, offset, size, mapping):
    if not size:
        return []
    end = offset + size
    assert end <= len(data)
    queue, seen, edits = [0], set(), []
    while queue:
        node = queue.pop()
        if node in seen:
            continue
        assert 0 <= node < size
        seen.add(node)
        terminal_size, start, _ = uleb(data, offset + node, end)
        terminal_end = start + terminal_size
        assert terminal_end < end
        if terminal_size:
            flags, pos, _ = uleb(data, start, terminal_end)
            if flags & 8:  # EXPORT_SYMBOL_FLAGS_REEXPORT
                old, pos, begin = uleb(data, pos, terminal_end)
                assert old in mapping
                write_uleb_fixed(data, begin, pos, mapping[old])
                edits.append((begin, old, mapping[old]))
        count = data[terminal_end]
        pos = terminal_end + 1
        for _ in range(count):
            while pos < end and data[pos] != 0:
                pos += 1
            assert pos < end
            child, pos, _ = uleb(data, pos + 1, end)
            queue.append(child)
    return edits


def deduplicate(original):
    data = bytearray(original)
    cmds = commands(data)
    seen, mapping, removals, libraries = {}, {0: 0}, set(), []
    kept = 0
    for cmd, pos, size in cmds:
        if cmd not in LOADS:
            continue
        name = dependency(data, pos, size)
        old = len(libraries) + 1
        libraries.append(name)
        if name in seen:
            canonical, first_cmd, first_pos = seen[name]
            # Combining weak/upward/reexport semantics would require a policy.
            assert cmd == first_cmd == 0xC, (name, 'non-ordinary duplicate')
            assert data[pos + 20:pos + 24] == data[first_pos + 20:first_pos + 24], (name, 'compatibility versions differ')
            mapping[old] = canonical
            removals.add(pos)
        else:
            kept += 1
            mapping[old] = kept
            seen[name] = (kept, cmd, pos)
    if not removals:
        return original, {'changed': False, 'libraries': libraries}
    assert len(libraries) <= 0xFD
    forbidden = {0x80000034, 0x16, 0x10}  # chained fixups, two-level hints, prebound dylib
    assert not any(cmd in forbidden for cmd, _, _ in cmds), 'Unsupported ordinal metadata'
    patches, regions = {}, []
    # Overlapping metadata is refused; avoid applying a mapping twice.
    def region(name, off, size):
        if not size:
            return False
        assert off >= 32 + struct.unpack_from('<I', data, 20)[0] and off + size <= len(data)
        assert not any(off < b and a < off + size for a, b in regions), name
        regions.append((off, off + size))
        return True
    for cmd, pos, size in cmds:
        if cmd in (0x22, 0x80000022):
            entries = struct.unpack_from('<10I', data, pos + 8)
            for name, index in [('bind', 2), ('weak_bind', 4), ('lazy_bind', 6)]:
                off, length = entries[index:index + 2]
                if region(name, off, length):
                    patches[name] = remap_bind(data, off, length, mapping)
            off, length = entries[8:10]
            if region('exports', off, length):
                patches['exports'] = remap_exports(data, off, length, mapping)
        elif cmd == 0x80000033:
            off, length = struct.unpack_from('<II', data, pos + 8)
            if region('exports_trie', off, length):
                patches['exports_trie'] = remap_exports(data, off, length, mapping)
        elif cmd == 2:
            off, count, _, _ = struct.unpack_from('<IIII', data, pos + 8)
            edits = []
            if region('symbols', off, count * 16):
                for i in range(count):
                    q = off + i * 16
                    typ = data[q + 4]
                    if typ & 0xE0 or not typ & 1 or (typ & 0xE) not in (0, 0xC):
                        continue
                    desc = struct.unpack_from('<H', data, q + 6)[0]
                    ordinal = desc >> 8
                    if ordinal >= 0xFE:
                        continue  # dynamic lookup / executable special
                    assert ordinal in mapping
                    struct.pack_into('<H', data, q + 6, (mapping[ordinal] << 8) | (desc & 255))
                    edits.append((q + 7, ordinal, mapping[ordinal]))
            patches['symbols'] = edits
    old_size = struct.unpack_from('<I', data, 20)[0]
    new_commands = b''.join(bytes(data[pos:pos + size]) for cmd, pos, size in cmds if pos not in removals)
    data[32:32 + old_size] = new_commands + b'\0' * (old_size - len(new_commands))
    struct.pack_into('<II', data, 16, len(cmds) - len(removals), len(new_commands))
    assert len(data) == len(original)
    expected = {16, 17, 18, 19, 20, 21, 22, 23}
    for i, (a, b) in enumerate(zip(original, data)):
        if a != b:
            assert i in expected or 32 <= i < 32 + old_size or any(start <= i < stop for start, stop in regions), hex(i)
    names = [dependency(data, p, n) for c, p, n in commands(data) if c in LOADS]
    assert len(names) == len(set(names)) == kept
    return bytes(data), {'changed': True, 'old_libraries': libraries, 'new_libraries': names,
                         'mapping': mapping, 'removed_commands': sorted(removals), 'patches': patches,
                         'old_sha256': hashlib.sha256(original).hexdigest(),
                         'new_sha256': hashlib.sha256(data).hexdigest()}
