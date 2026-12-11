import 'dart:js_interop';

@JS('navigator.userAgent')
external String get _userAgent;

/// The browser's user agent: the closest the web has to an OS version.
String osVersion() => _userAgent;
