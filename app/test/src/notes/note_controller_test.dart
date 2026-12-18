import 'dart:async';
import 'dart:convert';

import 'package:app/src/api/api_client.dart';
import 'package:app/src/api/api_exceptions.dart';
import 'package:app/src/config/app_config.dart';
import 'package:app/src/notes/note_controller.dart';
import 'package:app/src/realtime/ws_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared/shared.dart';

const _config = AppConfig(
  baseUrl: 'https://notes.example',
  apiKey: 'test-key',
  actor: 'cedric',
);

const _now = '2025-01-01T00:00:00.000Z';

Map<String, Object?> _noteJson({
  String id = '01H',
  String title = 'hello',
  String content = 'world',
  int version = 1,
  Map<String, Object?>? lock,
}) => <String, Object?>{
  'id': id,
  'title': title,
  'content': content,
  'version': version,
  'created_at': _now,
  'updated_at': _now,
  'lock': ?lock,
};

Map<String, Object?> _lockJson({
  String holder = 'cedric',
  String expiresAt = '2025-01-01T00:01:00.000Z',
}) => <String, Object?>{'holder': holder, 'expires_at': expiresAt};

void main() {
  group('NoteController', () {
    test(
      'open() fetches the note and asks the WS layer to subscribe',
      () async {
        var listGets = 0;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            listGets += 1;
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final subscribed = <String>[];
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          onSubscribe: subscribed.add,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();

        expect(listGets, 1);
        expect(subscribed, <String>['01H']);
        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.note?.id, '01H');
      },
    );

    test('enterEditMode acquires the lock and switches to editing', () async {
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson()), 200);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        return http.Response('unexpected ${request.url.path}', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        scheduler: (_) => Completer<void>().future, // never fire heartbeat
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();

      expect(ctrl.value.mode, NoteMode.editing);
      expect(ctrl.value.lock?.holder, 'cedric');
      expect(ctrl.value.editTitle, 'hello');
      expect(ctrl.value.editContent, 'world');
    });

    test(
      'enterEditMode re-fetches the note after the lock is acquired',
      () async {
        final calls = <String>[];
        var gets = 0;
        final mock = MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            gets += 1;
            return http.Response(
              jsonEncode(
                gets == 1
                    ? _noteJson(version: 1)
                    : _noteJson(
                        version: 2,
                        title: 'fresh',
                        content: 'server moved on',
                        lock: _lockJson(),
                      ),
              ),
              200,
            );
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          return http.Response('unexpected ${request.url.path}', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        expect(ctrl.value.note?.version, 1);

        await ctrl.enterEditMode();

        // Backlinks load fire-and-forget alongside `open()` (a separate,
        // unrelated concern from the lock re-fetch this test targets) and
        // can interleave anywhere in `calls`; filter it out.
        expect(calls.where((c) => !c.contains('/backlinks')), <String>[
          'GET /notes/01H',
          'POST /notes/01H/lock',
          'GET /notes/01H',
        ]);
        expect(ctrl.value.mode, NoteMode.editing);
        expect(ctrl.value.note?.version, 2);
        expect(ctrl.value.lock?.holder, 'cedric');
        expect(ctrl.value.editTitle, 'fresh');
        expect(ctrl.value.editContent, 'server moved on');
      },
    );

    test('enterEditMode releases the lock when the re-fetch fails', () async {
      final calls = <String>[];
      var gets = 0;
      final mock = MockClient((request) async {
        calls.add('${request.method} ${request.url.path}');
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          gets += 1;
          if (gets == 1) {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          return http.Response('boom', 500);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        if (request.method == 'DELETE' &&
            request.url.path == '/notes/01H/lock') {
          return http.Response('', 204);
        }
        return http.Response('unexpected ${request.url.path}', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        scheduler: (_) => Completer<void>().future,
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();

      expect(calls, contains('DELETE /notes/01H/lock'));
      expect(ctrl.value.mode, NoteMode.viewing);
      expect(ctrl.value.lock, isNull);
      expect(ctrl.value.editTitle, isNull);
      expect(ctrl.value.editContent, isNull);
      expect(ctrl.value.error, isA<ApiException>());
      expect(ctrl.value.note?.version, 1);
    });

    test(
      'enterEditMode on 423 stays in viewing mode with holder banner',
      () async {
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': 'locked',
                'lock': _lockJson(holder: 'alice'),
              }),
              423,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();

        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.lock?.holder, 'alice');
        expect(ctrl.value.error, isA<LockedException>());
      },
    );

    test('heartbeat fires at half the lock TTL while editing', () async {
      final scheduledDelays = <Duration>[];
      Completer<void>? gate;
      Completer<void> nextGate() {
        gate = Completer<void>();
        return gate!;
      }

      var heartbeats = 0;
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson()), 200);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        if (request.method == 'PUT' && request.url.path == '/notes/01H/lock') {
          heartbeats += 1;
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        return http.Response('unexpected', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        clock: () => DateTime.utc(2025, 1, 1, 0, 0, 0),
        scheduler: (d) async {
          scheduledDelays.add(d);
          await nextGate().future;
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();
      // The first scheduled delay should be exactly half the TTL (60s lock,
      // expires at 00:01:00; clock is 00:00:00 → halfTtl = 30s).
      expect(scheduledDelays, isNotEmpty);
      expect(scheduledDelays.first, const Duration(seconds: 30));
      expect(heartbeats, 0);

      // Release the gate so the heartbeat fires.
      gate!.complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(heartbeats, 1);
      expect(scheduledDelays.length, greaterThanOrEqualTo(2));
    });

    test('save sends If-Match with the loaded version', () async {
      String? sentIfMatch;
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson(version: 3)), 200);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        if (request.method == 'PUT' && request.url.path == '/notes/01H') {
          sentIfMatch = request.headers['if-match'];
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode(
              _noteJson(
                version: 4,
                title: body['title'] as String,
                content: body['content'] as String,
              ),
            ),
            200,
          );
        }
        return http.Response('unexpected', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        scheduler: (_) => Completer<void>().future,
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();
      ctrl.setEditTitle('hi');
      ctrl.setEditContent('updated');
      await ctrl.save();

      expect(sentIfMatch, '3');
      expect(ctrl.value.mode, NoteMode.editing);
      expect(ctrl.value.note?.version, 4);
      expect(ctrl.value.note?.content, 'updated');
    });

    test(
      'save transport failure keeps the draft and a retry re-sends',
      () async {
        var puts = 0;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'PUT' && request.url.path == '/notes/01H') {
            puts += 1;
            if (puts == 1) throw http.ClientException('offline');
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode(
                _noteJson(version: 2, content: body['content'] as String),
              ),
              200,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
          autosaveScheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();
        ctrl.setEditContent('draft');
        await ctrl.save();

        expect(puts, 1);
        expect(ctrl.value.mode, NoteMode.editing);
        expect(ctrl.value.error, isA<NetworkException>());
        expect(ctrl.value.editContent, 'draft');
        expect(ctrl.value.isDirty, isTrue);

        await ctrl.save();

        expect(puts, 2);
        expect(ctrl.value.mode, NoteMode.editing);
        expect(ctrl.value.error, isNull);
        expect(ctrl.value.note?.version, 2);
        expect(ctrl.value.isDirty, isFalse);
      },
    );

    test(
      'save 409 puts the controller into conflict mode with server state',
      () async {
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson(version: 1)), 200);
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'PUT' && request.url.path == '/notes/01H') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': 'version_conflict',
                'current': _noteJson(version: 7, content: 'theirs'),
              }),
              409,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();
        ctrl.setEditContent('mine');
        await ctrl.save();

        expect(ctrl.value.mode, NoteMode.conflict);
        expect(ctrl.value.conflictCurrent?.version, 7);
        expect(ctrl.value.conflictCurrent?.content, 'theirs');
        expect(ctrl.value.editContent, 'mine');
      },
    );

    test(
      'accepting the server version after a conflict is not shown as our save',
      () async {
        var puts = 0;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson(version: 1)), 200);
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'PUT' && request.url.path == '/notes/01H') {
            puts++;
            if (puts == 1) {
              return http.Response(
                jsonEncode(_noteJson(version: 2, content: 'first')),
                200,
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': 'version_conflict',
                'current': _noteJson(version: 7, content: 'theirs'),
              }),
              409,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();
        expect(ctrl.value.savedThisEdit, isFalse);
        ctrl.setEditContent('first');
        await ctrl.save();
        expect(ctrl.value.savedThisEdit, isTrue);
        ctrl.setEditContent('second');
        await ctrl.save();
        expect(ctrl.value.mode, NoteMode.conflict);

        ctrl.resolveConflictAcceptServer();

        expect(ctrl.value.note?.content, 'theirs');
        expect(ctrl.value.savedThisEdit, isFalse);
      },
    );

    test('save 423 mid-edit forces read-only with holder banner', () async {
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson()), 200);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        if (request.method == 'PUT' && request.url.path == '/notes/01H') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'error': 'locked',
              'lock': _lockJson(holder: 'alice'),
            }),
            423,
          );
        }
        return http.Response('unexpected', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        scheduler: (_) => Completer<void>().future,
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();
      await ctrl.save();

      expect(ctrl.value.mode, NoteMode.viewing);
      expect(ctrl.value.lock?.holder, 'alice');
      expect(ctrl.value.lockedByOtherBanner, contains('alice'));
    });

    test('exitEditing releases the lock and returns to viewing', () async {
      final calls = <String>[];
      final mock = MockClient((request) async {
        calls.add('${request.method} ${request.url.path}');
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson()), 200);
        }
        if (request.method == 'POST' && request.url.path == '/notes/01H/lock') {
          return http.Response(jsonEncode(_lockJson()), 200);
        }
        if (request.method == 'DELETE' &&
            request.url.path == '/notes/01H/lock') {
          return http.Response('', 204);
        }
        return http.Response('unexpected', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        scheduler: (_) => Completer<void>().future,
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      await ctrl.enterEditMode();
      await ctrl.exitEditing();

      expect(ctrl.value.mode, NoteMode.viewing);
      expect(ctrl.value.lock, isNull);
      expect(calls, contains('DELETE /notes/01H/lock'));
    });

    test('presence events update the viewers list', () async {
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/notes/01H') {
          return http.Response(jsonEncode(_noteJson()), 200);
        }
        return http.Response('unexpected', 500);
      });
      final api = RobotNotesClient(config: _config, httpClient: mock);
      final events = StreamController<RealtimeEvent>.broadcast();
      addTearDown(events.close);
      final ctrl = NoteController(
        api: api,
        noteId: '01H',
        actor: 'cedric',
        events: events.stream,
      );
      addTearDown(ctrl.dispose);

      await ctrl.open();
      events.add(
        const RealtimeMessage(
          PresenceEvent(noteId: '01H', viewers: <String>['cedric', 'alice']),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(ctrl.value.viewers, <String>['cedric', 'alice']);
    });

    test(
      'lock events update lock state without disturbing the editor',
      () async {
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final events = StreamController<RealtimeEvent>.broadcast();
        addTearDown(events.close);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          events: events.stream,
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        events.add(
          RealtimeMessage(
            LockEvent(
              noteId: '01H',
              holder: 'alice',
              expiresAt: DateTime.utc(2025, 1, 1, 0, 1),
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.lock?.holder, 'alice');

        // Now an unlock event clears it.
        events.add(const RealtimeMessage(LockEvent(noteId: '01H')));
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.value.lock, isNull);
      },
    );

    group('autosave', () {
      /// Standard editable-note mock: `GET`/`POST lock`/`PUT` all succeed,
      /// recording every `PUT /notes/01H` body in [puts].
      MockClient editableMock(List<String> puts) {
        return MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET' && path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'POST' && path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'PUT' && path == '/notes/01H') {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            puts.add(body['content'] as String);
            return http.Response(
              jsonEncode(
                _noteJson(
                  version: 2,
                  title: body['title'] as String,
                  content: body['content'] as String,
                ),
              ),
              200,
            );
          }
          return http.Response('unexpected', 500);
        });
      }

      test('fires a save ~2s after the last edit', () async {
        final puts = <String>[];
        Completer<void>? gate;
        Completer<void> nextGate() {
          gate = Completer<void>();
          return gate!;
        }

        final scheduledDelays = <Duration>[];
        final api = RobotNotesClient(
          config: _config,
          httpClient: editableMock(puts),
        );
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
          autosaveScheduler: (d) async {
            scheduledDelays.add(d);
            await nextGate().future;
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();
        ctrl.setEditContent('edited');

        expect(scheduledDelays, [const Duration(seconds: 2)]);
        expect(puts, isEmpty);

        gate!.complete();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(puts, ['edited']);
        expect(ctrl.value.mode, NoteMode.editing);
      });

      test(
        'a failed autosave keeps the draft and a manual retry saves',
        () async {
          final puts = <String>[];
          var offline = true;
          final mock = MockClient((request) async {
            final path = request.url.path;
            if (request.method == 'GET' && path == '/notes/01H') {
              return http.Response(jsonEncode(_noteJson()), 200);
            }
            if (request.method == 'POST' && path == '/notes/01H/lock') {
              return http.Response(jsonEncode(_lockJson()), 200);
            }
            if (request.method == 'PUT' && path == '/notes/01H') {
              if (offline) {
                offline = false;
                throw http.ClientException('offline');
              }
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              puts.add(body['content'] as String);
              return http.Response(
                jsonEncode(
                  _noteJson(version: 2, content: body['content'] as String),
                ),
                200,
              );
            }
            return http.Response('unexpected', 500);
          });
          Completer<void>? gate;
          final api = RobotNotesClient(config: _config, httpClient: mock);
          final ctrl = NoteController(
            api: api,
            noteId: '01H',
            actor: 'cedric',
            scheduler: (_) => Completer<void>().future,
            autosaveScheduler: (_) async {
              gate = Completer<void>();
              await gate!.future;
            },
          );
          addTearDown(ctrl.dispose);

          await ctrl.open();
          await ctrl.enterEditMode();
          ctrl.setEditContent('edited');
          gate!.complete();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(offline, isFalse);
          expect(puts, isEmpty);
          expect(ctrl.value.mode, NoteMode.editing);
          expect(ctrl.value.error, isA<NetworkException>());
          expect(ctrl.value.editContent, 'edited');

          await ctrl.save();

          expect(puts, ['edited']);
          expect(ctrl.value.mode, NoteMode.editing);
          expect(ctrl.value.error, isNull);
          expect(ctrl.value.isDirty, isFalse);
        },
      );

      test(
        'a new edit within the debounce window postpones the save',
        () async {
          final puts = <String>[];
          final gates = <Completer<void>>[];
          final api = RobotNotesClient(
            config: _config,
            httpClient: editableMock(puts),
          );
          final ctrl = NoteController(
            api: api,
            noteId: '01H',
            actor: 'cedric',
            scheduler: (_) => Completer<void>().future,
            autosaveScheduler: (_) async {
              final gate = Completer<void>();
              gates.add(gate);
              await gate.future;
            },
          );
          addTearDown(ctrl.dispose);

          await ctrl.open();
          await ctrl.enterEditMode();
          ctrl.setEditContent('one');
          await Future<void>.delayed(Duration.zero);
          ctrl.setEditContent('two');
          await Future<void>.delayed(Duration.zero);

          // Firing the first (stale) gate must not save — its generation was
          // superseded by the second edit's reschedule.
          gates.first.complete();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          expect(puts, isEmpty);

          gates.last.complete();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          expect(puts, ['two']);
        },
      );

      test('does not fire while the conflict view is shown', () async {
        var puts = 0;
        Completer<void>? gate;
        final mock = MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET' && path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson(version: 5)), 200);
          }
          if (request.method == 'POST' && path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'PUT' && path == '/notes/01H') {
            puts += 1;
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': 'version_conflict',
                'current': _noteJson(version: 7, content: 'server'),
              }),
              409,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
          autosaveScheduler: (_) async {
            gate = Completer<void>();
            await gate!.future;
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await ctrl.enterEditMode();
        ctrl.setEditContent('mine');
        gate!.complete();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(ctrl.value.mode, NoteMode.conflict);
        expect(puts, 1);
        final gateAfterConflict = gate;

        // Further edits (e.g. in the "Yours" pane) must not re-schedule an
        // autosave while still in conflict mode.
        ctrl.setEditContent('mine again');
        await Future<void>.delayed(Duration.zero);
        expect(gate, same(gateAfterConflict));
      });

      test(
        'does not save if no longer dirty when the debounce elapses',
        () async {
          final puts = <String>[];
          Completer<void>? gate;
          final api = RobotNotesClient(
            config: _config,
            httpClient: editableMock(puts),
          );
          final ctrl = NoteController(
            api: api,
            noteId: '01H',
            actor: 'cedric',
            scheduler: (_) => Completer<void>().future,
            autosaveScheduler: (_) async {
              gate = Completer<void>();
              await gate!.future;
            },
          );
          addTearDown(ctrl.dispose);

          await ctrl.open();
          await ctrl.enterEditMode();
          ctrl.setEditContent('changed');
          ctrl.setEditContent('world'); // back to the original content
          gate!.complete();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(puts, isEmpty);
        },
      );

      test(
        'cancelPendingAutosave stops a scheduled save from firing',
        () async {
          final puts = <String>[];
          Completer<void>? gate;
          final api = RobotNotesClient(
            config: _config,
            httpClient: editableMock(puts),
          );
          final ctrl = NoteController(
            api: api,
            noteId: '01H',
            actor: 'cedric',
            scheduler: (_) => Completer<void>().future,
            autosaveScheduler: (_) async {
              gate = Completer<void>();
              await gate!.future;
            },
          );
          addTearDown(ctrl.dispose);

          await ctrl.open();
          await ctrl.enterEditMode();
          ctrl.setEditContent('changed');
          ctrl.cancelPendingAutosave();
          gate!.complete();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(puts, isEmpty);
        },
      );
    });

    group('delete', () {
      /// Answers the load, the lock choreography, and `DELETE /notes/01H`
      /// with [deleteStatus]; records every request in [calls].
      MockClient deleteMock(List<String> calls, {int deleteStatus = 204}) {
        return MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          final path = request.url.path;
          if (request.method == 'GET' && path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'POST' && path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.method == 'DELETE' && path == '/notes/01H/lock') {
            return http.Response('', 204);
          }
          if (request.method == 'DELETE' && path == '/notes/01H') {
            return http.Response('', deleteStatus);
          }
          return http.Response('unexpected $path', 500);
        });
      }

      NoteController controller(MockClient mock) {
        final ctrl = NoteController(
          api: RobotNotesClient(config: _config, httpClient: mock),
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);
        return ctrl;
      }

      test('issues DELETE /notes/{id} and ends in the deleted state', () async {
        final calls = <String>[];
        final ctrl = controller(deleteMock(calls));

        await ctrl.open();
        await ctrl.delete();

        expect(calls.where((c) => !c.contains('/backlinks')), <String>[
          'GET /notes/01H',
          'DELETE /notes/01H',
        ]);
        expect(ctrl.value.mode, NoteMode.deleted);
        expect(ctrl.value.error, isNull);
      });

      test('while editing releases the lock first', () async {
        final calls = <String>[];
        final ctrl = controller(deleteMock(calls));

        await ctrl.open();
        await ctrl.enterEditMode();
        await ctrl.delete();

        expect(calls.sublist(calls.length - 2), <String>[
          'DELETE /notes/01H/lock',
          'DELETE /notes/01H',
        ]);
        expect(ctrl.value.mode, NoteMode.deleted);
        expect(ctrl.value.lock, isNull);
        expect(ctrl.value.editTitle, isNull);
        expect(ctrl.value.editContent, isNull);
      });

      test('on 404 treats the note as already deleted', () async {
        final ctrl = controller(deleteMock(<String>[], deleteStatus: 404));

        await ctrl.open();
        await ctrl.delete();

        expect(ctrl.value.mode, NoteMode.deleted);
        expect(ctrl.value.error, isNull);
      });

      test('on 500 keeps viewing mode and sets the error', () async {
        final ctrl = controller(deleteMock(<String>[], deleteStatus: 500));

        await ctrl.open();
        await ctrl.delete();

        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.note?.id, '01H');
        expect(ctrl.value.error, isA<ApiException>());
      });

      test('on 500 after releasing the lock falls back to viewing', () async {
        final ctrl = controller(deleteMock(<String>[], deleteStatus: 500));

        await ctrl.open();
        await ctrl.enterEditMode();
        await ctrl.delete();

        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.lock, isNull);
        expect(ctrl.value.editTitle, isNull);
        expect(ctrl.value.error, isA<ApiException>());
      });

      test('is ignored while the DELETE is already in flight', () async {
        final calls = <String>[];
        final gate = Completer<void>();
        final mock = MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.method == 'GET') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          await gate.future;
          return http.Response('', 204);
        });
        final ctrl = controller(mock);

        await ctrl.open();
        final first = ctrl.delete();
        expect(ctrl.value.mode, NoteMode.deleting);
        await ctrl.delete();
        gate.complete();
        await first;

        expect(calls.where((c) => c == 'DELETE /notes/01H').length, 1);
        expect(ctrl.value.mode, NoteMode.deleted);
      });
    });

    group('backlinks', () {
      test('open() loads backlinks alongside the note', () async {
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'GET' &&
              request.url.path == '/notes/01H/backlinks') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Object?>[
                  {
                    'id': '02H',
                    'title': 'Referencing note',
                    'snippet': 'links to [[hello]]',
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('unexpected ${request.url.path}', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
        addTearDown(ctrl.dispose);

        await ctrl.open();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(ctrl.value.backlinks, hasLength(1));
        expect(ctrl.value.backlinks.single.id, '02H');
        expect(ctrl.value.backlinks.single.title, 'Referencing note');
        expect(ctrl.value.backlinksLoading, isFalse);
      });

      test(
        'a failed backlinks fetch leaves an empty list, not an error',
        () async {
          final mock = MockClient((request) async {
            if (request.method == 'GET' && request.url.path == '/notes/01H') {
              return http.Response(jsonEncode(_noteJson()), 200);
            }
            return http.Response('boom', 500);
          });
          final api = RobotNotesClient(config: _config, httpClient: mock);
          final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
          addTearDown(ctrl.dispose);

          await ctrl.open();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(ctrl.value.backlinks, isEmpty);
          expect(ctrl.value.backlinksLoading, isFalse);
          expect(ctrl.value.error, isNull);
        },
      );
    });

    group('searchLinkTitles', () {
      test('queries GET /search and returns matching titles', () async {
        String? seenQuery;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'GET' && request.url.path == '/search') {
            seenQuery = request.url.queryParameters['q'];
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Object?>[
                  {
                    'id': '02H',
                    'title': 'Project Alpha',
                    'snippet': 's',
                    'rank': 1.0,
                    'updated_at': _now,
                  },
                  {
                    'id': '03H',
                    'title': 'Project Beta',
                    'snippet': 's',
                    'rank': 0.5,
                    'updated_at': _now,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('unexpected ${request.url.path}', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
        addTearDown(ctrl.dispose);

        final titles = await ctrl.searchLinkTitles('Proj');

        expect(seenQuery, 'Proj');
        expect(titles, ['Project Alpha', 'Project Beta']);
      });

      test('an empty query returns no titles without a request', () async {
        var searchCalls = 0;
        final mock = MockClient((request) async {
          if (request.url.path == '/search') searchCalls += 1;
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
        addTearDown(ctrl.dispose);

        final titles = await ctrl.searchLinkTitles('   ');

        expect(titles, isEmpty);
        expect(searchCalls, 0);
      });
    });

    group('move', () {
      NoteController controller(MockClient mock) {
        final ctrl = NoteController(
          api: RobotNotesClient(config: _config, httpClient: mock),
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);
        return ctrl;
      }

      test(
        'sends PUT /notes/{id} with the chosen path and current If-Match',
        () async {
          Map<String, dynamic>? body;
          String? ifMatch;
          final mock = MockClient((request) async {
            if (request.method == 'GET' && request.url.path == '/notes/01H') {
              return http.Response(jsonEncode(_noteJson(version: 3)), 200);
            }
            if (request.method == 'PUT' && request.url.path == '/notes/01H') {
              ifMatch = request.headers['if-match'];
              body = jsonDecode(request.body) as Map<String, dynamic>;
              return http.Response(jsonEncode(_noteJson(version: 4)), 200);
            }
            return http.Response('unexpected ${request.url.path}', 500);
          });
          final ctrl = controller(mock);

          await ctrl.open();
          await ctrl.move('Projects/Alpha');

          expect(ifMatch, '3');
          expect(body?['path'], 'Projects/Alpha');
          expect(ctrl.value.mode, NoteMode.viewing);
          expect(ctrl.value.note?.version, 4);
          expect(ctrl.value.error, isNull);
        },
      );

      test('409 path_conflict sets a PathConflictException and leaves the '
          'note open and unmoved', () async {
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            return http.Response(jsonEncode(_noteJson(version: 3)), 200);
          }
          if (request.method == 'PUT' && request.url.path == '/notes/01H') {
            return http.Response(
              jsonEncode(<String, Object?>{'error': 'path_conflict'}),
              409,
            );
          }
          return http.Response('unexpected ${request.url.path}', 500);
        });
        final ctrl = controller(mock);

        await ctrl.open();
        await ctrl.move('Projects/Alpha');

        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.note?.id, '01H');
        expect(ctrl.value.note?.version, 3);
        expect(ctrl.value.error, isA<PathConflictException>());
      });

      test(
        '423 surfaces the lock holder consistent with existing lock UX',
        () async {
          final mock = MockClient((request) async {
            if (request.method == 'GET' && request.url.path == '/notes/01H') {
              return http.Response(jsonEncode(_noteJson(version: 3)), 200);
            }
            if (request.method == 'PUT' && request.url.path == '/notes/01H') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'error': 'locked',
                  'lock': _lockJson(holder: 'alice'),
                }),
                423,
              );
            }
            return http.Response('unexpected ${request.url.path}', 500);
          });
          final ctrl = controller(mock);

          await ctrl.open();
          await ctrl.move('Projects/Alpha');

          expect(ctrl.value.mode, NoteMode.viewing);
          expect(ctrl.value.lock?.holder, 'alice');
          expect(ctrl.value.error, isA<LockedException>());
        },
      );
    });

    group('reload()', () {
      test(
        're-fetches the note and backlinks without re-subscribing',
        () async {
          var noteGets = 0;
          var backlinkGets = 0;
          final mock = MockClient((request) async {
            if (request.method == 'GET' && request.url.path == '/notes/01H') {
              noteGets += 1;
              return http.Response(
                jsonEncode(_noteJson(version: noteGets, title: 'v$noteGets')),
                200,
              );
            }
            if (request.method == 'GET' &&
                request.url.path == '/notes/01H/backlinks') {
              backlinkGets += 1;
              return http.Response(
                jsonEncode(<String, Object?>{'items': <Object?>[]}),
                200,
              );
            }
            return http.Response('unexpected', 500);
          });
          final api = RobotNotesClient(config: _config, httpClient: mock);
          final subscribed = <String>[];
          final ctrl = NoteController(
            api: api,
            noteId: '01H',
            actor: 'cedric',
            onSubscribe: subscribed.add,
          );
          addTearDown(ctrl.dispose);
          await ctrl.open();
          // Let the best-effort backlinks fetch from open() land.
          await Future<void>.delayed(Duration.zero);
          expect(noteGets, 1);
          expect(backlinkGets, 1);

          await ctrl.reload();
          await Future<void>.delayed(Duration.zero);

          expect(noteGets, 2);
          expect(backlinkGets, 2);
          expect(subscribed, <String>['01H'], reason: 'no second subscribe');
          expect(ctrl.value.mode, NoteMode.viewing);
          expect(ctrl.value.note?.version, 2);
          expect(ctrl.value.note?.title, 'v2');
        },
      );

      test('is a no-op while editing', () async {
        var noteGets = 0;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            noteGets += 1;
            return http.Response(jsonEncode(_noteJson()), 200);
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return http.Response(jsonEncode(_lockJson()), 200);
          }
          if (request.url.path == '/notes/01H/backlinks') {
            return http.Response(
              jsonEncode(<String, Object?>{'items': <Object?>[]}),
              200,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(
          api: api,
          noteId: '01H',
          actor: 'cedric',
          scheduler: (_) => Completer<void>().future,
          autosaveScheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);
        await ctrl.open();
        await ctrl.enterEditMode();
        expect(ctrl.value.mode, NoteMode.editing);
        final getsBefore = noteGets;

        await ctrl.reload();

        expect(noteGets, getsBefore);
        expect(ctrl.value.mode, NoteMode.editing);
      });

      test('a failed re-fetch sets error and keeps the loaded note', () async {
        var noteGets = 0;
        final mock = MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            noteGets += 1;
            if (noteGets == 1) {
              return http.Response(jsonEncode(_noteJson(title: 'kept')), 200);
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'error': 'internal',
                'message': 'boom',
              }),
              500,
            );
          }
          if (request.url.path == '/notes/01H/backlinks') {
            return http.Response(
              jsonEncode(<String, Object?>{'items': <Object?>[]}),
              200,
            );
          }
          return http.Response('unexpected', 500);
        });
        final api = RobotNotesClient(config: _config, httpClient: mock);
        final ctrl = NoteController(api: api, noteId: '01H', actor: 'cedric');
        addTearDown(ctrl.dispose);
        await ctrl.open();

        await ctrl.reload();

        expect(ctrl.value.error, isA<ApiException>());
        expect(ctrl.value.mode, NoteMode.viewing);
        expect(ctrl.value.note?.title, 'kept');
      });

      /// Backend whose `GET /notes/01H` and backlinks answers are handed
      /// out as completers, in request order, so a test can settle them in
      /// whatever order it wants. Every other request is answered at once.
      ({
        RobotNotesClient api,
        List<Completer<http.Response>> noteGets,
        List<Completer<http.Response>> backlinkGets,
      })
      deferredBackend() {
        final noteGets = <Completer<http.Response>>[];
        final backlinkGets = <Completer<http.Response>>[];
        final mock = MockClient((request) {
          if (request.method == 'GET' && request.url.path == '/notes/01H') {
            final c = Completer<http.Response>();
            noteGets.add(c);
            return c.future;
          }
          if (request.url.path == '/notes/01H/backlinks') {
            final c = Completer<http.Response>();
            backlinkGets.add(c);
            return c.future;
          }
          if (request.method == 'POST' &&
              request.url.path == '/notes/01H/lock') {
            return Future.value(http.Response(jsonEncode(_lockJson()), 200));
          }
          return Future.value(http.Response('unexpected', 500));
        });
        return (
          api: RobotNotesClient(config: _config, httpClient: mock),
          noteGets: noteGets,
          backlinkGets: backlinkGets,
        );
      }

      http.Response noteResponse({
        int version = 1,
        Map<String, Object?>? lock,
      }) => http.Response(
        jsonEncode(_noteJson(version: version, title: 'v$version', lock: lock)),
        200,
      );

      http.Response backlinksResponse(List<String> ids) => http.Response(
        jsonEncode(<String, Object?>{
          'items': [
            for (final id in ids)
              <String, Object?>{'id': id, 'title': id, 'snippet': ''},
          ],
        }),
        200,
      );

      /// Opens the note against [backend] and settles the initial fetches.
      Future<NoteController> openDeferred(
        ({
          RobotNotesClient api,
          List<Completer<http.Response>> noteGets,
          List<Completer<http.Response>> backlinkGets,
        })
        backend, {
        StreamController<RealtimeEvent>? events,
      }) async {
        final ctrl = NoteController(
          api: backend.api,
          noteId: '01H',
          actor: 'cedric',
          events: events?.stream,
          scheduler: (_) => Completer<void>().future,
          autosaveScheduler: (_) => Completer<void>().future,
        );
        addTearDown(ctrl.dispose);
        final opening = ctrl.open();
        await Future<void>.delayed(Duration.zero);
        backend.noteGets[0].complete(noteResponse());
        await opening;
        await Future<void>.delayed(Duration.zero);
        backend.backlinkGets[0].complete(backlinksResponse(const []));
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.value.note?.version, 1);
        return ctrl;
      }

      test(
        'a stale reload response does not overwrite a newer realtime refetch',
        () async {
          final backend = deferredBackend();
          final events = StreamController<RealtimeEvent>.broadcast();
          addTearDown(events.close);
          final ctrl = await openDeferred(backend, events: events);

          final reloading = ctrl.reload();
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(2));

          // Someone saves while the pull is in flight: the realtime refetch
          // starts second but answers first, with the newer version.
          events.add(
            const RealtimeMessage(
              ChangedEvent(
                noteId: '01H',
                version: 3,
                by: 'alice',
                action: ChangeAction.updated,
              ),
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(3));
          backend.noteGets[2].complete(noteResponse(version: 3));
          await Future<void>.delayed(Duration.zero);
          expect(ctrl.value.note?.version, 3);

          backend.noteGets[1].complete(noteResponse(version: 2));
          await reloading;

          expect(ctrl.value.note?.version, 3);
          expect(ctrl.value.note?.title, 'v3');
        },
      );

      test(
        'a stale realtime refetch does not overwrite a newer reload',
        () async {
          final backend = deferredBackend();
          final events = StreamController<RealtimeEvent>.broadcast();
          addTearDown(events.close);
          final ctrl = await openDeferred(backend, events: events);

          events.add(
            const RealtimeMessage(
              ChangedEvent(
                noteId: '01H',
                version: 2,
                by: 'alice',
                action: ChangeAction.updated,
              ),
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(2));

          final reloading = ctrl.reload();
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(3));
          backend.noteGets[2].complete(noteResponse(version: 3));
          await reloading;
          expect(ctrl.value.note?.version, 3);

          backend.noteGets[1].complete(noteResponse(version: 2));
          await Future<void>.delayed(Duration.zero);

          expect(ctrl.value.note?.version, 3);
        },
      );

      test(
        'a lock event during a pending reload wins over the response',
        () async {
          final backend = deferredBackend();
          final events = StreamController<RealtimeEvent>.broadcast();
          addTearDown(events.close);
          final ctrl = await openDeferred(backend, events: events);

          final reloading = ctrl.reload();
          await Future<void>.delayed(Duration.zero);

          events.add(
            RealtimeMessage(
              LockEvent(
                noteId: '01H',
                holder: 'alice',
                expiresAt: DateTime.utc(2025, 1, 1, 0, 1),
              ),
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(ctrl.value.lock?.holder, 'alice');

          // The response was produced before alice took the lock.
          backend.noteGets[1].complete(noteResponse(version: 2));
          await reloading;

          expect(ctrl.value.note?.version, 2, reason: 'content still lands');
          expect(ctrl.value.lock?.holder, 'alice', reason: 'newer lock kept');
        },
      );

      test(
        'a stale backlinks response does not overwrite a newer one',
        () async {
          final backend = deferredBackend();
          final ctrl = await openDeferred(backend);

          // Two reloads, each spawning a backlinks fetch; settle the newer
          // backlinks fetch first, then the older one.
          final first = ctrl.reload();
          await Future<void>.delayed(Duration.zero);
          backend.noteGets[1].complete(noteResponse(version: 2));
          await first;
          final second = ctrl.reload();
          await Future<void>.delayed(Duration.zero);
          backend.noteGets[2].complete(noteResponse(version: 3));
          await second;
          await Future<void>.delayed(Duration.zero);
          expect(backend.backlinkGets, hasLength(3));

          backend.backlinkGets[2].complete(backlinksResponse(const ['X']));
          await Future<void>.delayed(Duration.zero);
          expect(ctrl.value.backlinks.map((b) => b.id), ['X']);
          expect(ctrl.value.backlinksLoading, isFalse);

          backend.backlinkGets[1].complete(backlinksResponse(const []));
          await Future<void>.delayed(Duration.zero);

          expect(ctrl.value.backlinks.map((b) => b.id), ['X']);
          expect(ctrl.value.backlinksLoading, isFalse);
        },
      );

      test(
        'a reload that fails after the user entered edit mode records no error',
        () async {
          final backend = deferredBackend();
          final ctrl = await openDeferred(backend);

          final reloading = ctrl.reload();
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(2));

          // Entering edit mode acquires the lock and re-fetches the note
          // itself; that fetch succeeds first.
          final editing = ctrl.enterEditMode();
          await Future<void>.delayed(Duration.zero);
          expect(backend.noteGets, hasLength(3));
          backend.noteGets[2].complete(noteResponse(version: 2));
          await editing;
          expect(ctrl.value.mode, NoteMode.editing);

          backend.noteGets[1].complete(
            http.Response(
              jsonEncode(<String, Object?>{
                'error': 'internal',
                'message': 'boom',
              }),
              500,
            ),
          );
          await reloading;

          expect(ctrl.value.mode, NoteMode.editing);
          expect(ctrl.value.error, isNull);
          expect(ctrl.value.note?.version, 2);
        },
      );
    });
  });
}
