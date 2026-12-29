import 'package:web/web.dart';

/// Drops the query and the fragment of the page's URL, where a failed sign-in
/// comes back with its code or error, without loading the page again.
void clearReturnUrl() => window.history.replaceState(
  // Flutter keeps its own state on the entry.
  window.history.state,
  '',
  window.location.pathname,
);
