/// The events the package logs itself (docs/contract.md section 2.2).
/// `logEvent` refuses their names; the server accepts them from anyone.
const automaticEventNames = {
  'first_open',
  'session_start',
  'screen_view',
  'app_update',
};

/// What the automatic events of a session start depend on:
/// `firstOpenDone` and `lastAppVersion` are the stored `first_open_done`
/// and `last_app_version` (docs/contract.md section 4); `sessionStartFor`
/// is the session whose `session_start` was logged, kept in memory only,
/// since every cold start has a new session.
typedef AutomaticEventsState = ({
  bool firstOpenDone,
  String? lastAppVersion,
  String? sessionStartFor,
});

/// An automatic event to log: its name and parameters.
typedef AutomaticEvent = ({String name, Map<String, Object> parameters});

/// The automatic events due in [state] for the app at [appVersion] in the
/// session [sessionId], in the order they are logged, and the state to keep
/// once they are:
///
/// - `first_open`, until it was logged once on this install;
/// - `app_update` with `previous_app_version`, when a version was stored
///   and [appVersion] differs from it (so not on the first launch);
/// - `session_start`, once per session.
///
/// [appVersion] null means it is unknown: no `app_update`, and the stored
/// version is kept. Calling this again with the returned state yields no
/// event, so it can run both when a session starts and when analytics
/// collection is turned on.
({List<AutomaticEvent> events, AutomaticEventsState next}) dueAutomaticEvents(
  AutomaticEventsState state, {
  required String? appVersion,
  required String sessionId,
}) {
  final previous = state.lastAppVersion;
  return (
    events: [
      if (!state.firstOpenDone) (name: 'first_open', parameters: const {}),
      if (previous != null && appVersion != null && appVersion != previous)
        (name: 'app_update', parameters: {'previous_app_version': previous}),
      if (state.sessionStartFor != sessionId)
        (name: 'session_start', parameters: const {}),
    ],
    next: (
      firstOpenDone: true,
      lastAppVersion: appVersion ?? previous,
      sessionStartFor: sessionId,
    ),
  );
}
