import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/analytics/automatic_events.dart';

const AutomaticEventsState fresh = (
  firstOpenDone: false,
  lastAppVersion: null,
  sessionStartFor: null,
);

List<String> names(List<AutomaticEvent> events) => [
  for (final event in events) event.name,
];

void main() {
  test('the first launch logs first_open and session_start', () {
    final due = dueAutomaticEvents(fresh, appVersion: '1.0.0', sessionId: 's1');

    expect(names(due.events), ['first_open', 'session_start']);
    expect(due.events.map((event) => event.parameters), everyElement(isEmpty));
    expect(due.next, (
      firstOpenDone: true,
      lastAppVersion: '1.0.0',
      sessionStartFor: 's1',
    ));
  });

  test('nothing is due twice in the same session', () {
    final first = dueAutomaticEvents(
      fresh,
      appVersion: '1.0.0',
      sessionId: 's1',
    );
    final again = dueAutomaticEvents(
      first.next,
      appVersion: '1.0.0',
      sessionId: 's1',
    );

    expect(again.events, isEmpty);
    expect(again.next, first.next);
  });

  test('a new session logs only session_start', () {
    final due = dueAutomaticEvents(
      (firstOpenDone: true, lastAppVersion: '1.0.0', sessionStartFor: 's1'),
      appVersion: '1.0.0',
      sessionId: 's2',
    );

    expect(names(due.events), ['session_start']);
    expect(due.next.sessionStartFor, 's2');
  });

  test('a new version logs app_update with the previous one', () {
    final due = dueAutomaticEvents(
      (firstOpenDone: true, lastAppVersion: '1.0.0', sessionStartFor: null),
      appVersion: '1.1.0',
      sessionId: 's2',
    );

    expect(names(due.events), ['app_update', 'session_start']);
    expect(due.events.first.parameters, {'previous_app_version': '1.0.0'});
    expect(due.next.lastAppVersion, '1.1.0');
  });

  test('no app_update without a stored version, or with an unknown one', () {
    // An install that had first_open logged by an earlier package version.
    expect(
      names(
        dueAutomaticEvents(
          (firstOpenDone: true, lastAppVersion: null, sessionStartFor: null),
          appVersion: '2.0.0',
          sessionId: 's1',
        ).events,
      ),
      ['session_start'],
    );

    final unknown = dueAutomaticEvents(
      (firstOpenDone: true, lastAppVersion: '1.0.0', sessionStartFor: null),
      appVersion: null,
      sessionId: 's1',
    );
    expect(names(unknown.events), ['session_start']);
    expect(unknown.next.lastAppVersion, '1.0.0', reason: 'kept');
  });

  test('over many launches each event fires exactly once where due', () {
    var state = fresh;
    final logged = <String>[];
    void launch(String version, List<String> sessions) {
      for (final session in sessions) {
        final due = dueAutomaticEvents(
          state,
          appVersion: version,
          sessionId: session,
        );
        logged.addAll([
          for (final event in due.events)
            [event.name, ...event.parameters.values].join(' '),
        ]);
        state = due.next;
        // A session start and the consent switch can both ask in a session.
        expect(
          dueAutomaticEvents(
            state,
            appVersion: version,
            sessionId: session,
          ).events,
          isEmpty,
        );
      }
      // A cold start forgets the session_start, which a new session needs.
      state = (
        firstOpenDone: state.firstOpenDone,
        lastAppVersion: state.lastAppVersion,
        sessionStartFor: null,
      );
    }

    launch('1.0.0', ['a', 'b']);
    launch('1.0.0', ['c']);
    launch('1.1.0', ['d', 'e']);
    launch('1.1.0', ['f']);
    launch('1.0.0', ['g']);

    expect(logged, [
      'first_open',
      'session_start',
      'session_start',
      'session_start',
      'app_update 1.0.0',
      'session_start',
      'session_start',
      'session_start',
      'app_update 1.1.0',
      'session_start',
    ]);
  });
}
