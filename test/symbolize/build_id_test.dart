import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/symbolize/build_id.dart';

import 'helpers.dart';

const _id = '0123456789abcdef0123456789abcdef01234567';
const _uuidA = '3f1e2d4c5b6a79880123456789abcdef';
const _uuidB = 'aabbccddeeff00112233445566778899';

void main() {
  group('elfBuildId', () {
    test('reads the build ID of NDK-built .so files, 64- and 32-bit', () {
      expect(readBuildIds(fixture('libcrash.so').path), {
        '5dcd874900ddb3f0e7bb09da5491f3c7129bb8ca': null,
      });
      expect(readBuildIds(fixture('libcrash32.so').path), {
        '1d1961820afaae0b49b29a5cbad32c0dfa6da7da': null,
      });
    });

    test('is null for a .so linked without a build ID', () {
      expect(elfBuildId(reader(fixture('libnoid.so').readAsBytesSync())), null);
      expect(readBuildIds(fixture('libnoid.so').path), isEmpty);
    });

    test('finds the note in a segment or only in a section', () {
      for (final is64 in [true, false]) {
        expect(elfBuildId(reader(elf(_id, is64: is64))), _id);
        expect(elfBuildId(reader(elf(_id, is64: is64, segment: false))), _id);
      }
    });

    test('refuses big-endian, truncated and non-ELF files', () {
      final bigEndian = elf(_id)..[5] = 2;
      expect(elfBuildId(reader(bigEndian)), null);
      expect(elfBuildId(reader(Uint8List.sublistView(elf(_id), 0, 40))), null);
      expect(elfBuildId(reader(Uint8List.fromList('hello'.codeUnits))), null);
      expect(elfBuildId(reader(Uint8List(0))), null);
      expect(elfBuildId(reader(machO(arm64, _uuidA))), null);
    });
  });

  group('elfLayout', () {
    test('reads the machine and the first PT_LOAD vaddr', () {
      expect(readElfLayout(fixture('libcrash.so').path), (
        machine: 183,
        firstLoad: 0,
      ));
      expect(readElfLayout(fixture('libcrash32.so').path), (
        machine: 40,
        firstLoad: 0,
      ));
      expect(elfLayout(reader(elf(_id, firstLoad: 0x10000))), (
        machine: 183,
        firstLoad: 0x10000,
      ));
      expect(elfLayout(reader(elf(_id, segment: false))), (
        machine: 183,
        firstLoad: 0,
      ));
    });

    test('is null for other files', () {
      expect(elfLayout(reader(machO(arm64, _uuidA))), null);
      expect(readElfLayout('${fixture('libcrash.so').path}.missing'), null);
    });
  });

  group('machOUuids', () {
    test('reads the UUID and architecture of a thin dSYM', () {
      expect(machOUuids(reader(machO(arm64, _uuidA))), {_uuidA: 'arm64'});
      expect(machOUuids(reader(machO(arm64, _uuidA, subtype: 2))), {
        _uuidA: 'arm64e',
      });
      expect(machOUuids(reader(machO(x8664, _uuidA))), {_uuidA: 'x86_64'});
    });

    test('reads every slice of a universal binary, 32- and 64-bit', () {
      for (final is64 in [false, true]) {
        final bytes = fat([
          (x8664, machO(x8664, _uuidB)),
          (arm64, machO(arm64, _uuidA)),
        ], is64: is64);
        expect(machOUuids(reader(bytes)), {_uuidB: 'x86_64', _uuidA: 'arm64'});
      }
    });

    test('refuses big-endian, Java class and non-Mach-O files', () {
      final bigEndian = machO(arm64, _uuidA)
        ..setAll(0, [0xfe, 0xed, 0xfa, 0xcf]);
      expect(machOUuids(reader(bigEndian)), isEmpty);
      // 0xcafebabe, then Java 8's version: 52 would be the slice count.
      final javaClass = Uint8List.fromList([
        0xca,
        0xfe,
        0xba,
        0xbe,
        0,
        0,
        0,
        52,
      ]);
      expect(machOUuids(reader(javaClass)), isEmpty);
      expect(machOUuids(reader(elf(_id))), isEmpty);
      expect(machOUuids(reader(Uint8List(3))), isEmpty);
    });
  });

  group('scanDebugFiles', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('build_id_test'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('reads the accepted files, nested ones too', () {
      final so = File('${dir.path}/arm64-v8a/libcrash.so')
        ..createSync(recursive: true)
        ..writeAsBytesSync(fixture('libcrash.so').readAsBytesSync());
      final noId = File('${dir.path}/arm64-v8a/libnoid.so')
        ..writeAsBytesSync(fixture('libnoid.so').readAsBytesSync());
      final dwarf =
          File('${dir.path}/Runner.app.dSYM/Contents/Resources/DWARF/Runner')
            ..createSync(recursive: true)
            ..writeAsBytesSync(fat([(arm64, machO(arm64, _uuidA))]));
      File('${dir.path}/other.txt').writeAsBytesSync(elf(_id));

      expect(scanDebugFiles(dir, (path) => !path.endsWith('.txt')), {
        so.path: {'5dcd874900ddb3f0e7bb09da5491f3c7129bb8ca': null},
        noId.path: isEmpty,
        dwarf.path: {_uuidA: 'arm64'},
      });
    });

    test('gives no files for a missing directory', () {
      expect(
        scanDebugFiles(Directory('${dir.path}/nope'), (_) => true),
        isEmpty,
      );
    });
  });
}
