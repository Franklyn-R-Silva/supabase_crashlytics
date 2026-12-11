import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/url_pattern.dart';

void main() {
  group('reduceUrl', () {
    // url, method, host, path.
    const table = [
      // Query and fragment dropped, digits replaced.
      (
        'https://api.example.com/items/42?page=2#top',
        'GET',
        'api.example.com',
        '/items/*',
      ),
      ('https://a.com/a/1/b/22/c', 'GET', 'a.com', '/a/*/b/*/c'),
      // UUIDs in either case.
      (
        'https://a.com/users/0b4c3e1a-9f2d-4c8e-8a1b-2f3d4e5f6a7b/orders',
        'GET',
        'a.com',
        '/users/*/orders',
      ),
      (
        'https://a.com/users/0B4C3E1A-9F2D-4C8E-8A1B-2F3D4E5F6A7B',
        'GET',
        'a.com',
        '/users/*',
      ),
      // 16 or more hex characters; 15 are kept.
      ('https://a.com/blobs/deadbeefdeadbeef', 'GET', 'a.com', '/blobs/*'),
      (
        'https://a.com/blobs/507f1f77bcf86cd799439011',
        'GET',
        'a.com',
        '/blobs/*',
      ),
      ('https://a.com/blobs/DEADBEEFDEADBEEF00', 'GET', 'a.com', '/blobs/*'),
      (
        'https://a.com/blobs/deadbeefdeadbee',
        'GET',
        'a.com',
        '/blobs/deadbeefdeadbee',
      ),
      // Segments that are only partly ids are kept.
      (
        'https://a.com/v1/item-42/42abc/abc',
        'GET',
        'a.com',
        '/v1/item-42/42abc/abc',
      ),
      // Supabase: the filter is in the query.
      (
        'https://xyz.supabase.co/rest/v1/items?id=eq.42&select=*',
        'GET',
        'xyz.supabase.co',
        '/rest/v1/items',
      ),
      // Ports: explicit ones kept, default ones are not in the URL.
      (
        'http://localhost:54321/rest/v1/items',
        'GET',
        'localhost:54321',
        '/rest/v1/items',
      ),
      ('https://a.com:443/x', 'GET', 'a.com', '/x'),
      ('http://a.com:80/x', 'GET', 'a.com', '/x'),
      // IPv6 keeps its brackets.
      ('http://[::1]:8080/x/7', 'GET', '[::1]:8080', '/x/*'),
      ('http://[2001:DB8::1]/', 'GET', '[2001:db8::1]', '/'),
      // Empty paths and trailing slashes.
      ('https://a.com', 'GET', 'a.com', '/'),
      ('https://a.com?q=1#f', 'GET', 'a.com', '/'),
      ('https://a.com/items/', 'GET', 'a.com', '/items/'),
      ('https://a.com/items/7/', 'GET', 'a.com', '/items/*/'),
      // Percent-encoded segments: digits are decoded, the rest stays encoded.
      ('https://a.com/users/%31%32', 'GET', 'a.com', '/users/*'),
      ('https://a.com/files/caf%C3%A9', 'GET', 'a.com', '/files/caf%C3%A9'),
      ('https://a.com/files/a%2Fb/', 'GET', 'a.com', '/files/a%2Fb/'),
      // User info is never recorded; the host is lowercase; methods are upper.
      (
        'https://user:secret@API.Example.COM/x',
        'post',
        'api.example.com',
        '/x',
      ),
    ];
    for (final (url, method, host, path) in table) {
      test(url, () {
        final reduced = reduceUrl(Uri.parse(url), method);

        expect(reduced.host, host);
        expect(reduced.path, path);
        expect(reduced.name, '${method.toUpperCase()} $host$path');
      });
    }

    test('cuts every part to 100 characters', () {
      final url = Uri.parse('https://${'h' * 120}.com/${'p' * 120}');

      final reduced = reduceUrl(url, 'GET');

      expect(reduced.host, 'h' * 100);
      expect(reduced.path, '/${'p' * 99}');
      expect(reduced.name, 'GET ${'h' * 96}');
    });
  });

  group('cutChars', () {
    test('keeps a short string', () {
      expect(cutChars('abc', 3), 'abc');
      expect(cutChars('', 3), '');
    });

    test('counts code points, as the database does', () {
      // 3 code points in 6 UTF-16 units.
      expect(cutChars('😀😀😀', 3), '😀😀😀');
      expect(cutChars('é' * 100, 100), 'é' * 100);
    });

    test('never splits a surrogate pair', () {
      expect(cutChars('a😀b', 2), 'a😀');
      expect(cutChars('${'a' * 99}😀', 99), 'a' * 99);
      expect(cutChars('😀' * 101, 100), '😀' * 100);
    });
  });
}
