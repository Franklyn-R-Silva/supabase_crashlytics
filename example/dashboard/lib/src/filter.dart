/// The range and filters every page reads with: whole UTC days, as the
/// database counts days in UTC.
class DashFilter {
  /// Days [from] to [to] (exclusive), on [platform] and [appVersion] (null:
  /// all).
  const DashFilter({
    required this.from,
    required this.to,
    required this.label,
    this.platform,
    this.appVersion,
  });

  /// The last [days] days, today (UTC) included.
  factory DashFilter.lastDays(int days, {DateTime? now}) {
    final today = (now ?? DateTime.now()).toUtc();
    final to = DateTime.utc(today.year, today.month, today.day + 1);
    return DashFilter(
      from: to.subtract(Duration(days: days)),
      to: to,
      label: days == 1 ? 'Today' : 'Last $days days',
    );
  }

  /// The presets of the range menu, in days.
  static const presets = [1, 7, 30, 90];

  /// The longest range the database accepts, in days.
  static const maxDays = 400;

  /// The platforms an app can report from (docs/contract.md section 2.1).
  static const platforms = [
    'android',
    'ios',
    'web',
    'macos',
    'windows',
    'linux',
  ];

  /// Start of the range, UTC midnight.
  final DateTime from;

  /// End of the range, exclusive, UTC midnight.
  final DateTime to;

  /// How the range menu names it.
  final String label;

  /// Only this platform, or all.
  final String? platform;

  /// Only this app version, or all.
  final String? appVersion;

  /// This filter with another range.
  DashFilter withRange(DateTime from, DateTime to, String label) => DashFilter(
    from: from,
    to: to,
    label: label,
    platform: platform,
    appVersion: appVersion,
  );

  /// This filter on [platform] and [appVersion].
  DashFilter withFilters(String? platform, String? appVersion) => DashFilter(
    from: from,
    to: to,
    label: label,
    platform: platform,
    appVersion: appVersion,
  );

  /// The arguments every `crashlytics_dash_*` read takes.
  Map<String, Object?> get params => {
    'p_from': from.toIso8601String(),
    'p_to': to.toIso8601String(),
    'p_platform': platform,
    'p_app_version': appVersion,
  };
}
