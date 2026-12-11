import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Reads up to [length] bytes of a file at [offset]; fewer at its end.
typedef ReadAt = Uint8List Function(int offset, int length);

/// A file whose build ID matched, and the architecture of the Mach-O slice
/// that carries it (`null` for ELF).
typedef BuildIdMatch = ({String path, String? arch});

// The fields of a little-endian ELF header that the readers use.
typedef _ElfHeader = ({
  bool is64,
  int machine,
  int phoff,
  int phentsize,
  int phnum,
  int shoff,
  int shentsize,
  int shnum,
});

_ElfHeader? _elfHeader(ReadAt read) {
  final ident = read(0, 64);
  if (ident.length < 6 ||
      ident[0] != 0x7f ||
      ident[1] != 0x45 ||
      ident[2] != 0x4c ||
      ident[3] != 0x46) {
    return null;
  }
  final is64 = ident[4] == 2;
  // Android, iOS and desktop targets are all little-endian; a big-endian file
  // is refused rather than misread.
  if ((ident[4] != 1 && !is64) ||
      ident[5] != 1 ||
      ident.length < (is64 ? 64 : 52)) {
    return null;
  }
  final h = ByteData.sublistView(ident);
  int half(int at) => h.getUint16(at, Endian.little);
  return (
    is64: is64,
    machine: half(0x12),
    phoff: _word(is64, h, is64 ? 0x20 : 0x1c),
    phentsize: half(is64 ? 0x36 : 0x2a),
    phnum: half(is64 ? 0x38 : 0x2c),
    shoff: _word(is64, h, is64 ? 0x28 : 0x20),
    shentsize: half(is64 ? 0x3a : 0x2e),
    shnum: half(is64 ? 0x3c : 0x30),
  );
}

int _word(bool is64, ByteData d, int at) =>
    is64 ? d.getUint64(at, Endian.little) : d.getUint32(at, Endian.little);

// The program headers of [elf] as (type, offset, vaddr, filesz, align).
List<(int, int, int, int, int)> _segments(ReadAt read, _ElfHeader elf) {
  final is64 = elf.is64;
  if (elf.phoff <= 0 || elf.phentsize != (is64 ? 56 : 32)) return const [];
  final table = ByteData.sublistView(
    read(elf.phoff, elf.phnum * elf.phentsize),
  );
  return [
    for (
      var at = 0;
      at + elf.phentsize <= table.lengthInBytes;
      at += elf.phentsize
    )
      is64
          ? (
              table.getUint32(at, Endian.little),
              _word(true, table, at + 8),
              _word(true, table, at + 16),
              _word(true, table, at + 32),
              _word(true, table, at + 48),
            )
          : (
              table.getUint32(at, Endian.little),
              _word(false, table, at + 4),
              _word(false, table, at + 8),
              _word(false, table, at + 16),
              _word(false, table, at + 28),
            ),
  ];
}

/// The machine of a little-endian ELF file (`e_machine`: 183 for arm64) and
/// the lowest `p_vaddr` of its `PT_LOAD` segments, or `null` when [read] is
/// not such a file.
///
/// A native frame's offset counts from where the first segment was loaded;
/// llvm-symbolizer wants the address in the file, the offset plus this
/// vaddr (0 in the `.so` files of the NDK, but not in every linker's).
({int machine, int firstLoad})? elfLayout(ReadAt read) {
  final elf = _elfHeader(read);
  if (elf == null) return null;
  final loads = [
    for (final (type, _, vaddr, _, _) in _segments(read, elf))
      if (type == 1) vaddr, // PT_LOAD
  ];
  return (
    machine: elf.machine,
    firstLoad: loads.isEmpty ? 0 : loads.reduce(min),
  );
}

/// The GNU build ID of a little-endian ELF file as lowercase hex, or `null`
/// when [read] is not such a file or has no build ID.
///
/// Only headers and notes are read, so a 200 MB unstripped `libflutter.so`
/// costs a few kilobytes. The `PT_NOTE` segments are tried first, then the
/// `SHT_NOTE` sections, which a debug-only file may keep without segments.
String? elfBuildId(ReadAt read) {
  final elf = _elfHeader(read);
  if (elf == null) return null;
  final is64 = elf.is64;
  int word(ByteData d, int at) => _word(is64, d, at);

  // (offset, size, alignment) of every note area, segments first.
  final notes = <(int, int, int)>[
    for (final (type, offset, _, size, align) in _segments(read, elf))
      if (type == 4) (offset, size, align), // PT_NOTE
  ];
  final shoff = elf.shoff;
  final shentsize = elf.shentsize;
  if (shoff > 0 && shentsize == (is64 ? 64 : 40)) {
    final table = ByteData.sublistView(read(shoff, elf.shnum * shentsize));
    for (var i = 0; (i + 1) * shentsize <= table.lengthInBytes; i++) {
      final at = i * shentsize;
      if (table.getUint32(at + 4, Endian.little) != 7) continue; // SHT_NOTE
      notes.add(
        is64
            ? (word(table, at + 24), word(table, at + 32), word(table, at + 48))
            : (
                word(table, at + 16),
                word(table, at + 20),
                word(table, at + 32),
              ),
      );
    }
  }

  for (final (offset, size, align) in notes) {
    // Notes are 4-byte aligned unless the area says 8 (as .note.gnu.property).
    final pad = align == 8 ? 8 : 4;
    final area = read(offset, min(size, 1 << 16));
    final d = ByteData.sublistView(area);
    var at = 0;
    while (at + 12 <= area.length) {
      final namesz = d.getUint32(at, Endian.little);
      final descsz = d.getUint32(at + 4, Endian.little);
      final type = d.getUint32(at + 8, Endian.little);
      final desc = at + 12 + _align(namesz, pad);
      if (desc + descsz > area.length) break;
      // NT_GNU_BUILD_ID, owner "GNU\0".
      if (type == 3 &&
          namesz == 4 &&
          area[at + 12] == 0x47 &&
          area[at + 13] == 0x4e &&
          area[at + 14] == 0x55 &&
          descsz > 0) {
        return _hex(area, desc, descsz);
      }
      at = desc + _align(descsz, pad);
    }
  }
  return null;
}

/// The `LC_UUID` of every slice of a little-endian Mach-O file, keyed as
/// lowercase hex without dashes (the form crash reports carry) to the
/// slice's architecture (`arm64`, `x86_64`, …), or empty when [read] is not
/// such a file.
///
/// A universal (fat) binary has one UUID per slice, so the matching UUID
/// also picks the architecture to symbolicate with.
Map<String, String?> machOUuids(ReadAt read) {
  final head = read(0, 8);
  if (head.length < 8) return const {};
  final magic = ByteData.sublistView(head).getUint32(0);
  // The fat header is big-endian, as Apple defines it.
  if (magic == 0xcafebabe || magic == 0xcafebabf) {
    final is64 = magic == 0xcafebabf;
    final count = ByteData.sublistView(head).getUint32(4);
    // A Java class file shares the 0xcafebabe magic; its version is no slice
    // count.
    if (count == 0 || count > 32) return const {};
    final size = is64 ? 32 : 20;
    final table = ByteData.sublistView(read(8, count * size));
    final uuids = <String, String?>{};
    for (var i = 0; (i + 1) * size <= table.lengthInBytes; i++) {
      final at = i * size;
      final offset = is64 ? table.getUint64(at + 8) : table.getUint32(at + 8);
      final slice = _thinUuid((o, n) => read(offset + o, n));
      if (slice != null) uuids[slice.$1] = slice.$2;
    }
    return uuids;
  }
  final thin = _thinUuid(read);
  return thin == null ? const {} : {thin.$1: thin.$2};
}

(String, String?)? _thinUuid(ReadAt read) {
  final header = read(0, 32);
  if (header.length < 28) return null;
  final h = ByteData.sublistView(header);
  final magic = h.getUint32(0, Endian.little);
  if (magic != 0xfeedface && magic != 0xfeedfacf) return null;
  final ncmds = h.getUint32(16, Endian.little);
  final sizeofcmds = h.getUint32(20, Endian.little);
  // Real load commands take a few kilobytes; the cap keeps a corrupt size
  // from allocating gigabytes.
  final commands = read(
    magic == 0xfeedfacf ? 32 : 28,
    min(sizeofcmds, 1 << 20),
  );
  final c = ByteData.sublistView(commands);
  var at = 0;
  for (var i = 0; i < ncmds && at + 8 <= commands.length; i++) {
    final cmd = c.getUint32(at, Endian.little);
    final size = c.getUint32(at + 4, Endian.little);
    if (cmd == 0x1b && size >= 24 && at + 24 <= commands.length) {
      return (
        _hex(commands, at + 8, 16),
        _arch(h.getInt32(4, Endian.little), h.getInt32(8, Endian.little)),
      );
    }
    if (size < 8) break;
    at += size;
  }
  return null;
}

String? _arch(int cpu, int subtype) => switch (cpu) {
  0x0100000c => (subtype & 0xff) == 2 ? 'arm64e' : 'arm64',
  0x01000007 => 'x86_64',
  _ => null,
};

/// The build IDs of the file at [path]: its ELF build ID or the UUIDs of its
/// Mach-O slices, each with the slice's architecture. Empty for any other
/// file, or one that cannot be read.
Map<String, String?> readBuildIds(String path) =>
    _withFile(path, const {}, (read) {
      final elf = elfBuildId(read);
      return elf != null ? {elf: null} : machOUuids(read);
    });

/// [elfLayout] of the file at [path]; `null` when it cannot be read.
({int machine, int firstLoad})? readElfLayout(String path) =>
    _withFile(path, null, elfLayout);

T _withFile<T>(String path, T unreadable, T Function(ReadAt read) body) {
  RandomAccessFile? file;
  try {
    file = File(path).openSync();
    final f = file;
    // A corrupt header can point past 2^63, which reads as negative.
    return body((offset, length) {
      if (offset < 0 || length <= 0) return Uint8List(0);
      f.setPositionSync(offset);
      return f.readSync(length);
    });
  } on FileSystemException {
    return unreadable;
  } finally {
    file?.closeSync();
  }
}

/// Every file under [dir] that [include] accepts, with its build IDs as
/// [readBuildIds] gives them (empty for a file without one). A missing or
/// unreadable directory gives no files.
Map<String, Map<String, String?>> scanDebugFiles(
  Directory dir,
  bool Function(String path) include,
) {
  try {
    return {
      for (final entity in dir.listSync(recursive: true))
        if (entity is File && include(entity.path))
          entity.path: readBuildIds(entity.path),
    };
  } on FileSystemException {
    // Reported per crash as a missing file.
    return const {};
  }
}

int _align(int n, int to) => (n + to - 1) & ~(to - 1);

String _hex(Uint8List bytes, int at, int length) => [
  for (var i = at; i < at + length; i++)
    bytes[i].toRadixString(16).padLeft(2, '0'),
].join();
