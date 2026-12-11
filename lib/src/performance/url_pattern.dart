/// The most characters of a trace name and of an attribute value
/// (docs/contract.md section 2.2).
const maxTraceChars = 100;

/// [text] cut to at most [max] characters, counted as the database counts
/// them (Unicode code points), never splitting a surrogate pair.
String cutChars(String text, int max) {
  // A string of at most max UTF-16 units has at most max code points.
  if (text.length <= max) return text;
  return String.fromCharCodes(text.runes.take(max));
}

final _variableSegment = RegExp(
  r'^(\d+|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{16,})$',
  caseSensitive: false,
);

/// The `host`, `path` and `name` of the `http` trace of a [method] request
/// to [url] (docs/contract.md section 2.2).
///
/// `host` keeps an explicit port and the brackets of an IPv6 address, and
/// leaves out the user info. `path` is the URL's path, `/` when empty, with
/// every segment that is all digits, a UUID or 16 or more hex characters
/// replaced by `*`; the query and fragment are dropped. `name` is
/// `METHOD host/path`. Each is cut to [maxTraceChars] characters.
({String host, String path, String name}) reduceUrl(Uri url, String method) {
  final host = [
    if (url.host.contains(':')) '[${url.host}]' else url.host,
    if (url.hasPort) ':${url.port}',
  ].join();
  // Uri normalizes percent-encoded digits and letters, so `%31%32` is
  // already `12` here.
  final path = url.path.isEmpty
      ? '/'
      : url.path
            .split('/')
            .map(
              (segment) => _variableSegment.hasMatch(segment) ? '*' : segment,
            )
            .join('/');
  return (
    host: cutChars(host, maxTraceChars),
    path: cutChars(path, maxTraceChars),
    name: cutChars('${method.toUpperCase()} $host$path', maxTraceChars),
  );
}
