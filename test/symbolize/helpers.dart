import 'dart:io';
import 'dart:typed_data';

import 'package:supabase_crashlytics/src/symbolize/build_id.dart';

/// A file of `test/fixtures/symbolize/`.
///
/// The `.so` files were built from `crash.c` with the NDK 28.2 clang:
/// `clang --target=aarch64-linux-android24 -fPIC -shared -gline-tables-only
/// -O1 -nostdlib -Wl,--build-id=sha1` (`libcrash.so`), the same for
/// `armv7a-linux-androideabi24` without `-g` (`libcrash32.so`) and with
/// `-Wl,--build-id=none` (`libnoid.so`). `llvm_symbolizer*.json`, `retrace*`
/// and `flutter_symbolize*` are real outputs of those tools (the Dart trace
/// from `dart compile exe --extra-gen-snapshot-options=--obfuscate -S`, decoded
/// by the native_stack_traces decoder that `flutter symbolize` runs);
/// `atos.txt` follows the format of atos(1).
File fixture(String name) => File('test/fixtures/symbolize/$name');

/// [bytes] as a [ReadAt].
ReadAt reader(Uint8List bytes) =>
    (offset, length) => Uint8List.sublistView(
      bytes,
      offset.clamp(0, bytes.length),
      (offset + length).clamp(0, bytes.length),
    );

/// The bytes of a hex string.
List<int> unhex(String hex) => [
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
];

/// A minimal little-endian ELF file with the GNU build ID [buildId], behind
/// another note, in a `PT_NOTE` segment or, with [segment] false, only in a
/// `SHT_NOTE` section.
Uint8List elf(String buildId, {bool is64 = true, bool segment = true}) {
  final notes = BytesBuilder()
    ..add(_note(1, 'Android', [24, 0, 0, 0]))
    ..add(_note(3, 'GNU', unhex(buildId)));
  final note = notes.toBytes();
  final header = is64 ? 64 : 52;
  final phentsize = is64 ? 56 : 32;
  final shentsize = is64 ? 64 : 40;
  final noteAt = header + (segment ? phentsize : 0);
  final shoff = noteAt + note.length;
  final out = ByteData(shoff + (segment ? 0 : 2 * shentsize));
  final bytes = out.buffer.asUint8List()
    ..setAll(0, [0x7f, 0x45, 0x4c, 0x46, is64 ? 2 : 1, 1, 1]);
  void word(int at, int value) => is64
      ? out.setUint64(at, value, Endian.little)
      : out.setUint32(at, value, Endian.little);
  void half(int at, int value) => out.setUint16(at, value, Endian.little);
  half(0x10, 3); // ET_DYN
  if (segment) {
    word(is64 ? 0x20 : 0x1c, header);
    half(is64 ? 0x36 : 0x2a, phentsize);
    half(is64 ? 0x38 : 0x2c, 1);
    out.setUint32(header, 4, Endian.little); // PT_NOTE
    if (is64) {
      word(header + 8, noteAt);
      word(header + 32, note.length);
      word(header + 48, 4);
    } else {
      word(header + 4, noteAt);
      word(header + 16, note.length);
      word(header + 28, 4);
    }
  } else {
    word(is64 ? 0x28 : 0x20, shoff);
    half(is64 ? 0x3a : 0x2e, shentsize);
    half(is64 ? 0x3c : 0x30, 2);
    final s = shoff + shentsize; // after the null section
    out.setUint32(s + 4, 7, Endian.little); // SHT_NOTE
    if (is64) {
      word(s + 24, noteAt);
      word(s + 32, note.length);
      word(s + 48, 4);
    } else {
      word(s + 16, noteAt);
      word(s + 20, note.length);
      word(s + 32, 4);
    }
  }
  bytes.setAll(noteAt, note);
  return bytes;
}

Uint8List _note(int type, String name, List<int> desc) {
  int pad(int n) => (n + 3) & ~3;
  final nameBytes = [...name.codeUnits, 0];
  final out = ByteData(12 + pad(nameBytes.length) + pad(desc.length))
    ..setUint32(0, nameBytes.length, Endian.little)
    ..setUint32(4, desc.length, Endian.little)
    ..setUint32(8, type, Endian.little);
  return out.buffer.asUint8List()
    ..setAll(12, nameBytes)
    ..setAll(12 + pad(nameBytes.length), desc);
}

/// `CPU_TYPE_ARM64`.
const arm64 = 0x0100000c;

/// `CPU_TYPE_X86_64`.
const x8664 = 0x01000007;

/// A minimal little-endian 64-bit Mach-O dSYM for [cpu] with the UUID
/// [uuid], whose `LC_UUID` comes after an `LC_SYMTAB`.
Uint8List machO(int cpu, String uuid, {int subtype = 0}) {
  const commands = 24 + 24;
  final out = ByteData(32 + commands)
    ..setUint32(0, 0xfeedfacf, Endian.little)
    ..setInt32(4, cpu, Endian.little)
    ..setInt32(8, subtype, Endian.little)
    ..setUint32(12, 0xa, Endian.little) // MH_DSYM
    ..setUint32(16, 2, Endian.little)
    ..setUint32(20, commands, Endian.little)
    ..setUint32(32, 0x2, Endian.little) // LC_SYMTAB
    ..setUint32(36, 24, Endian.little)
    ..setUint32(56, 0x1b, Endian.little) // LC_UUID
    ..setUint32(60, 24, Endian.little);
  return out.buffer.asUint8List()..setAll(64, unhex(uuid));
}

/// A universal binary of [slices], with 32-bit or ([is64]) 64-bit offsets.
Uint8List fat(List<(int, Uint8List)> slices, {bool is64 = false}) {
  const align = 0x1000;
  final out = ByteData(align * (slices.length + 1))
    ..setUint32(0, is64 ? 0xcafebabf : 0xcafebabe)
    ..setUint32(4, slices.length);
  final bytes = out.buffer.asUint8List();
  for (final (i, (cpu, slice)) in slices.indexed) {
    final entry = 8 + i * (is64 ? 32 : 20);
    final offset = align * (i + 1);
    out.setInt32(entry, cpu);
    if (is64) {
      out
        ..setUint64(entry + 8, offset)
        ..setUint64(entry + 16, slice.length);
    } else {
      out
        ..setUint32(entry + 8, offset)
        ..setUint32(entry + 12, slice.length);
    }
    bytes.setAll(offset, slice);
  }
  return bytes;
}

/// A [ProcessResult] as a tool would give.
ProcessResult result(String stdout, {int exitCode = 0, String stderr = ''}) =>
    ProcessResult(1, exitCode, stdout, stderr);

/// Records each call and answers by the executable's file name.
class FakeRunner {
  /// Every call, the executable first.
  final calls = <List<String>>[];

  /// What each tool answers, by file name.
  final answers = <String, ProcessResult Function(List<String> args)>{};

  /// The [ProcessRunner].
  Future<ProcessResult> call(String executable, List<String> args) async {
    calls.add([executable, ...args]);
    final answer = answers[executable.split('/').last];
    if (answer == null) throw ProcessException(executable, args, 'not faked');
    return answer(args);
  }
}

/// An Android SDK, NDK and PATH with empty tool files, under [root].
Map<String, String> fakeToolchain(Directory root) {
  for (final path in [
    'sdk/cmdline-tools/latest/bin/retrace',
    'sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer',
    'bin/flutter',
    'bin/atos',
  ]) {
    File('${root.path}/$path').createSync(recursive: true);
  }
  return {'ANDROID_HOME': '${root.path}/sdk', 'PATH': '${root.path}/bin'};
}

/// A stand-in for computeFingerprint: the hash names the top frame.
({String hash, String title, String subtitle}) fakeFingerprint({
  required String kind,
  required String exceptionType,
  String? message,
  required List<Map<String, Object?>> frames,
  required Set<String> inAppPackages,
}) => (
  hash: [
    kind,
    exceptionType,
    frames.first['symbol'],
    ...inAppPackages,
  ].join('|'),
  title: '${frames.first['file']} - ${frames.first['symbol']}',
  subtitle: '$exceptionType: $message',
);

final _dartFrame = RegExp(r'^#\d+\s+(.+) \((.+?)(?::(\d+))?(?::(\d+))?\)$');

/// A stand-in for the Dart stack trace parser: `#0 symbol (file:line:col)`.
List<Map<String, Object?>> fakeDartParser(String trace) => [
  for (final line in trace.split('\n'))
    if (_dartFrame.firstMatch(line.trim()) case final m?)
      {
        'symbol': m[1],
        'file': m[2],
        'line': m[3] == null ? null : int.parse(m[3]!),
        'column': m[4] == null ? null : int.parse(m[4]!),
      },
];
