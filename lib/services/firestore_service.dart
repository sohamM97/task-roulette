import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import '../data/character_choice.dart';
import '../data/xp_config.dart';
import '../models/task.dart';
import '../utils/display_utils.dart' show debugLog;

/// Firestore REST API service for cloud sync.
/// All operations use the Firestore v1 REST API with Firebase ID token auth.
class FirestoreService {
  static const _projectId = String.fromEnvironment(
    'FIREBASE_PROJECT_ID',
    defaultValue: '',
  );

  static const _baseUrl =
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents';

  static const _httpTimeout = Duration(seconds: 30);

  // SEC-fix INFO-12: length caps for untrusted remote string fields (sync_ids are
  // ~36-char UUIDs; type fields are short enums). Oversized values from a corrupted
  // or hostile Firestore document are truncated rather than persisted as-is.
  static const _maxSyncIdLen = 50;
  static const _maxTypeFieldLen = 20;

  /// Optional HTTP client for dependency injection (testing).
  /// When null, uses the top-level http functions.
  final http.Client? _client;

  /// Creates a FirestoreService. Pass a [client] for testing.
  FirestoreService({http.Client? client}) : _client = client;

  bool get isConfigured => _projectId.isNotEmpty;

  Map<String, String> _headers(String idToken) => {
        'Authorization': 'Bearer $idToken',
        'Content-Type': 'application/json',
      };

  Future<http.Response> _get(Uri url, {required Map<String, String> headers}) {
    final future = _client != null
        ? _client.get(url, headers: headers)
        : http.get(url, headers: headers);
    return future.timeout(_httpTimeout);
  }

  Future<http.Response> _post(Uri url, {required Map<String, String> headers, Object? body}) {
    final future = _client != null
        ? _client.post(url, headers: headers, body: body)
        : http.post(url, headers: headers, body: body);
    return future.timeout(_httpTimeout);
  }

  String _tasksPath(String uid) => '$_baseUrl/users/$uid/tasks';
  String _relationshipsPath(String uid) => '$_baseUrl/users/$uid/relationships';
  String _dependenciesPath(String uid) => '$_baseUrl/users/$uid/dependencies';
  String _todaysFivePath(String uid) => '$_baseUrl/users/$uid/todays_five';
  String _schedulesPath(String uid) => '$_baseUrl/users/$uid/schedules';
  String _xpEventsPath(String uid) => '$_baseUrl/users/$uid/xp_events';

  // --- Push ---

  /// Pushes tasks to Firestore using batch commit (up to 500 per batch).
  Future<void> pushTasks(String uid, String idToken, List<Task> tasks) async {
    if (tasks.isEmpty) return;
    // Process in batches of 500 (Firestore limit)
    for (var i = 0; i < tasks.length; i += 500) {
      final batch = tasks.skip(i).take(500).toList();
      final writes = batch.map((task) => {
            'update': {
              'name': 'projects/$_projectId/databases/(default)/documents/users/$uid/tasks/${task.syncId}',
              'fields': taskToFirestoreFields(task),
            },
          }).toList();

      final commitUrl = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
      );
      final response = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': writes}),
      );
      if (response.statusCode != 200) {
        throw FirestoreException('Push tasks failed: ${response.statusCode} ${response.body}');
      }
    }
  }

  /// Pushes relationships to Firestore.
  Future<void> pushRelationships(
    String uid,
    String idToken,
    List<({String parentSyncId, String childSyncId})> relationships,
  ) async {
    if (relationships.isEmpty) return;
    for (var i = 0; i < relationships.length; i += 500) {
      final batch = relationships.skip(i).take(500).toList();
      final now = DateTime.now().millisecondsSinceEpoch;
      final writes = batch.map((rel) {
        final docId = '${rel.parentSyncId}_${rel.childSyncId}';
        return {
          'update': {
            'name': 'projects/$_projectId/databases/(default)/documents/users/$uid/relationships/$docId',
            'fields': {
              'parent_sync_id': {'stringValue': rel.parentSyncId},
              'child_sync_id': {'stringValue': rel.childSyncId},
              'updated_at': {'integerValue': now.toString()},
            },
          },
        };
      }).toList();

      final commitUrl = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
      );
      final response = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': writes}),
      );
      if (response.statusCode != 200) {
        throw FirestoreException('Push relationships failed: ${response.statusCode} ${response.body}');
      }
    }
  }

  /// Pushes dependencies to Firestore.
  Future<void> pushDependencies(
    String uid,
    String idToken,
    List<({String taskSyncId, String dependsOnSyncId})> dependencies,
  ) async {
    if (dependencies.isEmpty) return;
    for (var i = 0; i < dependencies.length; i += 500) {
      final batch = dependencies.skip(i).take(500).toList();
      final now = DateTime.now().millisecondsSinceEpoch;
      final writes = batch.map((dep) {
        final docId = '${dep.taskSyncId}_${dep.dependsOnSyncId}';
        return {
          'update': {
            'name': 'projects/$_projectId/databases/(default)/documents/users/$uid/dependencies/$docId',
            'fields': {
              'task_sync_id': {'stringValue': dep.taskSyncId},
              'depends_on_sync_id': {'stringValue': dep.dependsOnSyncId},
              'updated_at': {'integerValue': now.toString()},
            },
          },
        };
      }).toList();

      final commitUrl = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
      );
      final response = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': writes}),
      );
      if (response.statusCode != 200) {
        throw FirestoreException('Push dependencies failed: ${response.statusCode} ${response.body}');
      }
    }
  }

  /// Soft-deletes a task by setting deleted_at + updated_at (tombstone).
  /// Delta pulls pick this up and remove the task locally on other devices.
  //
  // CR-fix I-49: was a hard Firestore DELETE with no tombstone. Tasks (unlike
  // relationships/deps/schedules) therefore never propagated deletions — the
  // task row survived every pull on other devices and resurrected on re-edit.
  // Now writes a tombstone like the other entity types so deletion is durable.
  Future<void> deleteTask(String uid, String idToken, String syncId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _softDelete('users/$uid/tasks/$syncId', idToken, {
      'sync_id': {'stringValue': syncId},
      'updated_at': {'integerValue': now.toString()},
      'deleted_at': {'integerValue': now.toString()},
    });
  }

  /// Soft-deletes a relationship by setting deleted_at + updated_at (tombstone).
  /// Delta pulls will pick this up and apply the deletion locally.
  Future<void> deleteRelationship(
    String uid,
    String idToken,
    String parentSyncId,
    String childSyncId,
  ) async {
    final docId = '${parentSyncId}_$childSyncId';
    final now = DateTime.now().millisecondsSinceEpoch;
    // Pass the RELATIVE document path — _softDelete prepends the resource
    // prefix. Bug fix: previously passed _relationshipsPath (a full REST URL),
    // producing an invalid `projects/.../documents/https://.../users/...` name
    // that Firestore rejected, so tombstone writes failed and remote deletions
    // never propagated (the sync_queue entry stayed stuck).
    await _softDelete('users/$uid/relationships/$docId', idToken, {
      'parent_sync_id': {'stringValue': parentSyncId},
      'child_sync_id': {'stringValue': childSyncId},
      'updated_at': {'integerValue': now.toString()},
      'deleted_at': {'integerValue': now.toString()},
    });
  }

  /// Soft-deletes a dependency by setting deleted_at + updated_at (tombstone).
  Future<void> deleteDependency(
    String uid,
    String idToken,
    String taskSyncId,
    String dependsOnSyncId,
  ) async {
    final docId = '${taskSyncId}_$dependsOnSyncId';
    final now = DateTime.now().millisecondsSinceEpoch;
    // Relative path — see deleteRelationship for why a full URL here is a bug.
    await _softDelete('users/$uid/dependencies/$docId', idToken, {
      'task_sync_id': {'stringValue': taskSyncId},
      'depends_on_sync_id': {'stringValue': dependsOnSyncId},
      'updated_at': {'integerValue': now.toString()},
      'deleted_at': {'integerValue': now.toString()},
    });
  }

  // --- Check ---

  /// Returns true if the user has any task documents in Firestore.
  Future<bool> hasRemoteData(String uid, String idToken) async {
    final url = Uri.parse('${_tasksPath(uid)}?pageSize=1');
    final response = await _get(url, headers: _headers(idToken));
    if (response.statusCode != 200) {
      throw FirestoreException('Check remote data failed: ${response.statusCode}');
    }
    final body = json.decode(response.body) as Map<String, dynamic>;
    final docs = body['documents'] as List<dynamic>? ?? [];
    return docs.isNotEmpty;
  }

  // --- Pull ---

  /// Pulls tasks updated since [lastSyncAt] (epoch millis).
  /// If null, pulls all tasks.
  Future<List<Task>> pullTasksSince(
    String uid,
    String idToken, {
    int? lastSyncAt,
  }) async {
    if (lastSyncAt != null) {
      // Use structured query to filter by updated_at
      return _queryTasksUpdatedSince(uid, idToken, lastSyncAt);
    }
    // Pull all
    return _listAllTasks(uid, idToken);
  }

  /// Pulls all relationships.
  Future<List<({String parentSyncId, String childSyncId})>> pullAllRelationships(
    String uid,
    String idToken,
  ) async {
    final results = <({String parentSyncId, String childSyncId})>[];
    String? pageToken;
    do {
      var url = '${_relationshipsPath(uid)}?pageSize=300';
      if (pageToken != null) url += '&pageToken=$pageToken';
      final response = await _get(Uri.parse(url), headers: _headers(idToken));
      if (response.statusCode != 200) {
        throw FirestoreException('Pull relationships failed: ${response.statusCode}');
      }
      final body = json.decode(response.body) as Map<String, dynamic>;
      final docs = body['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        final fields = (doc as Map<String, dynamic>)['fields'] as Map<String, dynamic>?;
        if (fields == null) continue;
        // Skip tombstoned docs — full pull only includes live data
        if (_intFieldNullable(fields, 'deleted_at') != null) continue;
        final parentSyncId = _stringField(fields, 'parent_sync_id', maxLength: _maxSyncIdLen);
        final childSyncId = _stringField(fields, 'child_sync_id', maxLength: _maxSyncIdLen);
        if (parentSyncId != null && childSyncId != null) {
          results.add((parentSyncId: parentSyncId, childSyncId: childSyncId));
        }
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return results;
  }

  /// Pulls relationships updated since [lastSyncAt] using a structured query.
  Future<List<({String parentSyncId, String childSyncId, bool deleted})>> pullRelationshipsSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': 'relationships'}],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query relationships failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <({String parentSyncId, String childSyncId, bool deleted})>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      final parentSyncId = _stringField(fields, 'parent_sync_id', maxLength: _maxSyncIdLen);
      final childSyncId = _stringField(fields, 'child_sync_id', maxLength: _maxSyncIdLen);
      final deletedAt = _intFieldNullable(fields, 'deleted_at');
      if (parentSyncId != null && childSyncId != null) {
        results.add((parentSyncId: parentSyncId, childSyncId: childSyncId, deleted: deletedAt != null));
      }
    }
    return results;
  }

  /// Pulls all dependencies.
  Future<List<({String taskSyncId, String dependsOnSyncId})>> pullAllDependencies(
    String uid,
    String idToken,
  ) async {
    final results = <({String taskSyncId, String dependsOnSyncId})>[];
    String? pageToken;
    do {
      var url = '${_dependenciesPath(uid)}?pageSize=300';
      if (pageToken != null) url += '&pageToken=$pageToken';
      final response = await _get(Uri.parse(url), headers: _headers(idToken));
      if (response.statusCode != 200) {
        throw FirestoreException('Pull dependencies failed: ${response.statusCode}');
      }
      final body = json.decode(response.body) as Map<String, dynamic>;
      final docs = body['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        final fields = (doc as Map<String, dynamic>)['fields'] as Map<String, dynamic>?;
        if (fields == null) continue;
        // Skip tombstoned docs — full pull only includes live data
        if (_intFieldNullable(fields, 'deleted_at') != null) continue;
        final taskSyncId = _stringField(fields, 'task_sync_id', maxLength: _maxSyncIdLen);
        final dependsOnSyncId = _stringField(fields, 'depends_on_sync_id', maxLength: _maxSyncIdLen);
        if (taskSyncId != null && dependsOnSyncId != null) {
          results.add((taskSyncId: taskSyncId, dependsOnSyncId: dependsOnSyncId));
        }
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return results;
  }

  /// Pulls dependencies updated since [lastSyncAt] using a structured query.
  /// Includes tombstoned docs (deleted_at set) so caller can apply deletions.
  Future<List<({String taskSyncId, String dependsOnSyncId, bool deleted})>> pullDependenciesSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': 'dependencies'}],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query dependencies failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <({String taskSyncId, String dependsOnSyncId, bool deleted})>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      final taskSyncId = _stringField(fields, 'task_sync_id', maxLength: _maxSyncIdLen);
      final dependsOnSyncId = _stringField(fields, 'depends_on_sync_id', maxLength: _maxSyncIdLen);
      final deletedAt = _intFieldNullable(fields, 'deleted_at');
      if (taskSyncId != null && dependsOnSyncId != null) {
        results.add((taskSyncId: taskSyncId, dependsOnSyncId: dependsOnSyncId, deleted: deletedAt != null));
      }
    }
    return results;
  }

  // --- Schedules ---

  /// Pushes schedule entries to Firestore.
  Future<void> pushSchedules(
    String uid,
    String idToken,
    List<Map<String, dynamic>> schedules,
  ) async {
    if (schedules.isEmpty) return;
    for (var i = 0; i < schedules.length; i += 500) {
      final batch = schedules.skip(i).take(500).toList();
      final writes = batch.map((s) {
        final syncId = s['sync_id'] as String;
        final fields = <String, dynamic>{
          'task_sync_id': {'stringValue': s['task_sync_id'] as String},
          'schedule_type': {'stringValue': s['schedule_type'] as String},
        };
        if (s['day_of_week'] != null) {
          fields['day_of_week'] = {'integerValue': (s['day_of_week'] as int).toString()};
        }
        if (s['updated_at'] != null) {
          fields['updated_at'] = {'integerValue': (s['updated_at'] as int).toString()};
        }
        return {
          'update': {
            'name': 'projects/$_projectId/databases/(default)/documents/users/$uid/schedules/$syncId',
            'fields': fields,
          },
        };
      }).toList();

      final commitUrl = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
      );
      final response = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': writes}),
      );
      if (response.statusCode != 200) {
        throw FirestoreException('Push schedules failed: ${response.statusCode} ${response.body}');
      }
    }
  }

  /// Soft-deletes a schedule by setting deleted_at + updated_at (tombstone).
  Future<void> deleteSchedule(
    String uid,
    String idToken,
    String scheduleSyncId,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // Relative path — see deleteRelationship for why a full URL here is a bug.
    await _softDelete('users/$uid/schedules/$scheduleSyncId', idToken, {
      'updated_at': {'integerValue': now.toString()},
      'deleted_at': {'integerValue': now.toString()},
    });
  }

  /// Pulls all schedules from Firestore.
  Future<List<Map<String, dynamic>>> pullAllSchedules(
    String uid,
    String idToken,
  ) async {
    final results = <Map<String, dynamic>>[];
    String? pageToken;
    do {
      var url = '${_schedulesPath(uid)}?pageSize=300';
      if (pageToken != null) url += '&pageToken=$pageToken';
      final response = await _get(Uri.parse(url), headers: _headers(idToken));
      if (response.statusCode != 200) {
        throw FirestoreException('Pull schedules failed: ${response.statusCode}');
      }
      final body = json.decode(response.body) as Map<String, dynamic>;
      final docs = body['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        final fields = (doc as Map<String, dynamic>)['fields'] as Map<String, dynamic>?;
        if (fields == null) continue;
        // Skip tombstoned docs — full pull only includes live data
        if (_intFieldNullable(fields, 'deleted_at') != null) continue;
        final docName = doc['name'] as String;
        final syncId = docName.split('/').last;
        results.add({
          'sync_id': syncId,
          'task_sync_id': _stringField(fields, 'task_sync_id', maxLength: _maxSyncIdLen) ?? '',
          'schedule_type': _enumField(fields, 'schedule_type', _scheduleTypes, 'weekly'),
          'day_of_week': _intFieldNullable(fields, 'day_of_week'),
          'updated_at': _intFieldNullable(fields, 'updated_at'),
        });
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return results;
  }

  /// Pulls schedules updated since [lastSyncAt] using a structured query.
  Future<List<Map<String, dynamic>>> pullSchedulesSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': 'schedules'}],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query schedules failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <Map<String, dynamic>>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      final docName = doc['name'] as String;
      final syncId = docName.split('/').last;
      results.add({
        'sync_id': syncId,
        'task_sync_id': _stringField(fields, 'task_sync_id', maxLength: _maxSyncIdLen) ?? '',
        'schedule_type': _enumField(fields, 'schedule_type', _scheduleTypes, 'weekly'),
        'day_of_week': _intFieldNullable(fields, 'day_of_week'),
        'updated_at': _intFieldNullable(fields, 'updated_at'),
        'deleted': _intFieldNullable(fields, 'deleted_at') != null,
      });
    }
    return results;
  }

  // --- XP Events ---

  /// Pushes xp_events to Firestore using batch commit (up to 500 per batch).
  Future<void> pushXpEvents(
    String uid,
    String idToken,
    List<Map<String, dynamic>> xpEvents,
  ) async {
    if (xpEvents.isEmpty) return;
    // updated_at lets other devices find this event in a delta pull. The
    // whole document is replaced, which also clears the deleted_at of an
    // event that was revoked and then awarded again.
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < xpEvents.length; i += 500) {
      final batch = xpEvents.skip(i).take(500).toList();
      final writes = batch.map((e) {
        final syncId = e['sync_id'] as String;
        final fields = <String, dynamic>{
          'event_type': {'stringValue': e['event_type'] as String},
          'xp_amount': {'integerValue': (e['xp_amount'] as int).toString()},
          'date': {'stringValue': e['date'] as String},
          'created_at': {'integerValue': (e['created_at'] as int).toString()},
          'updated_at': {'integerValue': now.toString()},
        };
        if (e['task_sync_id'] != null) {
          fields['task_sync_id'] = {'stringValue': e['task_sync_id'] as String};
        }
        return {
          'update': {
            'name': 'projects/$_projectId/databases/(default)/documents/users/$uid/xp_events/$syncId',
            'fields': fields,
          },
        };
      }).toList();

      final commitUrl = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
      );
      final response = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': writes}),
      );
      if (response.statusCode != 200) {
        throw FirestoreException('Push xp_events failed: ${response.statusCode} ${response.body}');
      }
    }
  }

  /// Soft-deletes an xp_event: sets deleted_at so other devices see the
  /// removal in their delta pull. A hard delete would leave nothing for a
  /// delta pull to find.
  Future<void> deleteXpEvent(
    String uid,
    String idToken,
    String xpEventSyncId,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // Relative path — see deleteRelationship for why a full URL here is a bug.
    await _softDelete('users/$uid/xp_events/$xpEventSyncId', idToken, {
      'updated_at': {'integerValue': now.toString()},
      'deleted_at': {'integerValue': now.toString()},
    });
  }

  /// Pulls xp_events updated since [lastSyncAt], tombstones included.
  /// Each result has a `deleted` flag; tombstones carry only `sync_id`.
  Future<List<Map<String, dynamic>>> pullXpEventsSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': 'xp_events'}],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query xp_events failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <Map<String, dynamic>>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      final syncId = (doc['name'] as String).split('/').last;
      if (_intFieldNullable(fields, 'deleted_at') != null) {
        results.add({'sync_id': syncId, 'deleted': true});
        continue;
      }
      results.add(_xpEventFromFields(syncId, fields));
    }
    return results;
  }

  /// Queries the xp_events dated on or after [sinceDate]. Tombstones have no
  /// `date` field, so the query never returns them.
  Future<List<Map<String, dynamic>>> _pullXpEventsFromDate(
    String uid,
    String idToken,
    String sinceDate,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': 'xp_events'}],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'date'},
              'op': 'GREATER_THAN_OR_EQUAL',
              'value': {'stringValue': sinceDate},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query xp_events failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <Map<String, dynamic>>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      if (_intFieldNullable(fields, 'deleted_at') != null) continue;
      final syncId = (doc['name'] as String).split('/').last;
      results.add(_xpEventFromFields(syncId, fields));
    }
    return results;
  }

  Map<String, dynamic> _xpEventFromFields(
      String syncId, Map<String, dynamic> fields) {
    return {
      'sync_id': syncId,
      'event_type': _stringField(fields, 'event_type', maxLength: _maxTypeFieldLen) ?? '',
      'xp_amount': _intField(fields, 'xp_amount'),
      'task_sync_id': _stringField(fields, 'task_sync_id', maxLength: _maxSyncIdLen),
      'date': _stringField(fields, 'date', maxLength: _maxTypeFieldLen) ?? '',
      'created_at': _intField(fields, 'created_at'),
      'deleted': false,
    };
  }

  /// Pulls all live (not tombstoned) xp_events from Firestore, or with
  /// [sinceDate] (YYYY-MM-DD) only those dated on or after it.
  Future<List<Map<String, dynamic>>> pullAllXpEvents(
    String uid,
    String idToken, {
    String? sinceDate,
  }) async {
    if (sinceDate != null) {
      return _pullXpEventsFromDate(uid, idToken, sinceDate);
    }
    final results = <Map<String, dynamic>>[];
    String? pageToken;
    do {
      var url = '${_xpEventsPath(uid)}?pageSize=300';
      if (pageToken != null) url += '&pageToken=$pageToken';
      final response = await _get(Uri.parse(url), headers: _headers(idToken));
      if (response.statusCode != 200) {
        throw FirestoreException('Pull xp_events failed: ${response.statusCode}');
      }
      final body = json.decode(response.body) as Map<String, dynamic>;
      final docs = body['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        final fields = (doc as Map<String, dynamic>)['fields'] as Map<String, dynamic>?;
        if (fields == null) continue;
        // Skip tombstoned docs — full pull only includes live data
        if (_intFieldNullable(fields, 'deleted_at') != null) continue;
        final docName = doc['name'] as String;
        final syncId = docName.split('/').last;
        results.add(_xpEventFromFields(syncId, fields));
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return results;
  }

  // --- Today's 5 ---

  /// Pushes Today's 5 state for a given date to Firestore.
  /// Each date is one document: users/{uid}/todays_five/{date}
  Future<void> pushTodaysFive(
    String uid,
    String idToken,
    String date,
    List<Map<String, dynamic>> entries,
    List<String> suppressedSyncIds,
    int updatedAt,
  ) async {
    final docPath =
        'projects/$_projectId/databases/(default)/documents/users/$uid/todays_five/$date';
    final commitUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
    );
    final entryValues = entries.map((e) => {
          'mapValue': {
            'fields': {
              'task_sync_id': {'stringValue': e['task_sync_id'] as String},
              'is_completed': {'booleanValue': e['is_completed'] as bool},
              'is_worked_on': {'booleanValue': e['is_worked_on'] as bool},
              'is_pinned': {'booleanValue': e['is_pinned'] as bool},
              'sort_order': {'integerValue': (e['sort_order'] as int).toString()},
            },
          },
        }).toList();
    // Deadline-today suppressions travel with the state so a removal of a
    // due-today task on one device isn't re-auto-pinned (and pushed back) by
    // another device's reconcile.
    final suppressedValues =
        suppressedSyncIds.map((id) => {'stringValue': id}).toList();

    final response = await _post(
      commitUrl,
      headers: _headers(idToken),
      body: json.encode({
        'writes': [
          {
            'update': {
              'name': docPath,
              'fields': {
                'entries': {
                  'arrayValue': {'values': entryValues},
                },
                'deadline_suppressed_sync_ids': {
                  'arrayValue': {'values': suppressedValues},
                },
                'updated_at': {'integerValue': updatedAt.toString()},
              },
            },
          },
        ],
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException(
          'Push todays_five failed: ${response.statusCode} ${response.body}');
    }
  }

  /// Pulls Today's 5 state for a given date from Firestore.
  /// Returns null if no document exists (404).
  Future<({List<Map<String, dynamic>> entries, List<String> suppressedSyncIds, int updatedAt})?> pullTodaysFive(
    String uid,
    String idToken,
    String date,
  ) async {
    final url = Uri.parse('${_todaysFivePath(uid)}/$date');
    final response =
        await _get(url, headers: _headers(idToken));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw FirestoreException(
          'Pull todays_five failed: ${response.statusCode} ${response.body}');
    }
    final body = json.decode(response.body) as Map<String, dynamic>;
    final fields = body['fields'] as Map<String, dynamic>?;
    if (fields == null) return null;

    final updatedAt = _intField(fields, 'updated_at');

    // Parse the deadline suppression list (absent on docs written before this
    // field existed → empty, which is a safe no-op).
    final suppressedSyncIds = <String>[];
    final suppressedArray = ((fields['deadline_suppressed_sync_ids']
            as Map<String, dynamic>?)?['arrayValue'] as Map<String, dynamic>?)?['values']
        as List<dynamic>?;
    if (suppressedArray != null) {
      for (final v in suppressedArray) {
        final s = (v as Map<String, dynamic>)['stringValue'] as String?;
        if (s != null) suppressedSyncIds.add(s);
      }
    }

    final entriesField = fields['entries'] as Map<String, dynamic>?;
    final arrayValues =
        (entriesField?['arrayValue'] as Map<String, dynamic>?)?['values']
            as List<dynamic>?;
    if (arrayValues == null) {
      return (
        entries: <Map<String, dynamic>>[],
        suppressedSyncIds: suppressedSyncIds,
        updatedAt: updatedAt,
      );
    }

    final entries = <Map<String, dynamic>>[];
    for (final v in arrayValues) {
      final mapFields =
          ((v as Map<String, dynamic>)['mapValue'] as Map<String, dynamic>?)?['fields']
              as Map<String, dynamic>?;
      if (mapFields == null) continue;
      entries.add({
        'task_sync_id': _stringField(mapFields, 'task_sync_id', maxLength: _maxSyncIdLen) ?? '',
        'is_completed': _boolField(mapFields, 'is_completed'),
        'is_worked_on': _boolField(mapFields, 'is_worked_on'),
        'is_pinned': _boolField(mapFields, 'is_pinned'),
        'sort_order': _intField(mapFields, 'sort_order'),
      });
    }
    return (entries: entries, suppressedSyncIds: suppressedSyncIds, updatedAt: updatedAt);
  }

  // --- Character ---

  /// Saves the user's character as one document:
  /// users/{uid}/settings/character
  Future<void> pushCharacter(
    String uid,
    String idToken,
    CharacterChoice choice,
  ) async {
    final commitUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
    );
    final response = await _post(
      commitUrl,
      headers: _headers(idToken),
      body: json.encode({
        'writes': [
          {
            'update': {
              'name':
                  'projects/$_projectId/databases/(default)/documents/users/$uid/settings/character',
              'fields': {
                'class': {'stringValue': choice.rankClass.name},
                'gender': {'stringValue': choice.gender.name},
                'updated_at': {'integerValue': choice.updatedAt.toString()},
              },
            },
          },
        ],
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException(
          'Push character failed: ${response.statusCode} ${response.body}');
    }
  }

  /// Reads the user's character. Returns null if none was saved yet (404).
  ///
  /// Throws [FirestoreException] for a class or gender this app version does
  /// not know. Returning null would let the caller overwrite it.
  Future<CharacterChoice?> pullCharacter(String uid, String idToken) async {
    final response = await _get(
        Uri.parse('$_baseUrl/users/$uid/settings/character'),
        headers: _headers(idToken));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw FirestoreException(
          'Pull character failed: ${response.statusCode} ${response.body}');
    }
    final body = json.decode(response.body) as Map<String, dynamic>;
    final fields = body['fields'] as Map<String, dynamic>? ?? const {};
    final rankClass = RankClass.values.asNameMap()[
        _stringField(fields, 'class', maxLength: _maxTypeFieldLen)];
    final gender = RankGender.values.asNameMap()[
        _stringField(fields, 'gender', maxLength: _maxTypeFieldLen)];
    if (rankClass == null || gender == null) {
      throw FirestoreException('Pull character failed: unknown class or gender');
    }
    return CharacterChoice(
      rankClass: rankClass,
      gender: gender,
      updatedAt: _intField(fields, 'updated_at'),
    );
  }

  // --- Private helpers ---

  Future<List<Task>> _listAllTasks(String uid, String idToken) async {
    final tasks = <Task>[];
    String? pageToken;
    do {
      var url = '${_tasksPath(uid)}?pageSize=300';
      if (pageToken != null) url += '&pageToken=$pageToken';
      final response = await _get(Uri.parse(url), headers: _headers(idToken));
      if (response.statusCode != 200) {
        throw FirestoreException('List tasks failed: ${response.statusCode}');
      }
      final body = json.decode(response.body) as Map<String, dynamic>;
      final docs = body['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        // CR-fix I-49: skip task tombstones (deleted_at set) — full pull is
        // live data only, exactly like pullAllRelationships.
        final fields = (doc as Map<String, dynamic>)['fields'] as Map<String, dynamic>?;
        if (fields != null && _intFieldNullable(fields, 'deleted_at') != null) {
          continue;
        }
        final task = taskFromFirestoreDoc(doc);
        if (task != null) tasks.add(task);
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return tasks;
  }

  /// Pulls task deltas since [lastSyncAt] (epoch millis), surfacing tombstones.
  //
  // CR-fix I-49: the plain [_queryTasksUpdatedSince] runs [taskFromFirestoreDoc]
  // which turns a tombstone (no `name` field) into an empty-named Task instead
  // of a deletion. This variant reports `deleted: true` for tombstoned docs so
  // the pull can remove the task locally.
  Future<List<({Task? task, String syncId, bool deleted})>> pullTaskDeltasSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [
            {'collectionId': 'tasks'},
          ],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query tasks failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return [];
    final results = <({Task? task, String syncId, bool deleted})>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final fields = doc['fields'] as Map<String, dynamic>?;
      if (fields == null) continue;
      final name = doc['name'] as String? ?? '';
      final syncId = name.split('/').last;
      if (syncId.isEmpty) continue;
      if (_intFieldNullable(fields, 'deleted_at') != null) {
        results.add((task: null, syncId: syncId, deleted: true));
      } else {
        final task = taskFromFirestoreDoc(doc);
        if (task != null) {
          results.add((task: task, syncId: syncId, deleted: false));
        }
      }
    }
    return results;
  }

  Future<List<Task>> _queryTasksUpdatedSince(
    String uid,
    String idToken,
    int lastSyncAt,
  ) async {
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [
            {'collectionId': 'tasks'},
          ],
          'where': {
            'fieldFilter': {
              'field': {'fieldPath': 'updated_at'},
              'op': 'GREATER_THAN',
              'value': {'integerValue': lastSyncAt.toString()},
            },
          },
        },
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Query tasks failed: ${response.statusCode}');
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) {
      throw FirestoreException('Unexpected query response format');
    }
    final results = decoded;
    final tasks = <Task>[];
    for (final result in results) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final task = taskFromFirestoreDoc(doc);
      if (task != null) tasks.add(task);
    }
    return tasks;
  }

  @visibleForTesting
  Map<String, dynamic> taskToFirestoreFields(Task task) {
    return {
      'name': {'stringValue': task.name},
      'created_at': {'integerValue': task.createdAt.toString()},
      if (task.completedAt != null)
        'completed_at': {'integerValue': task.completedAt.toString()},
      if (task.startedAt != null)
        'started_at': {'integerValue': task.startedAt.toString()},
      if (task.url != null) 'url': {'stringValue': task.url},
      if (task.skippedAt != null)
        'skipped_at': {'integerValue': task.skippedAt.toString()},
      'priority': {'integerValue': task.priority.toString()},
      if (task.lastWorkedAt != null)
        'last_worked_at': {'integerValue': task.lastWorkedAt.toString()},
      if (task.repeatInterval != null)
        'repeat_interval': {'stringValue': task.repeatInterval},
      if (task.nextDueAt != null)
        'next_due_at': {'integerValue': task.nextDueAt.toString()},
      'updated_at': {'integerValue': (task.updatedAt ?? DateTime.now().millisecondsSinceEpoch).toString()},
      if (task.isSomeday) 'is_someday': {'booleanValue': true},
      if (task.isScheduleOverride) 'is_schedule_override': {'booleanValue': true},
      if (task.isInbox) 'is_inbox': {'booleanValue': true},
      if (task.deadline != null) 'deadline': {'stringValue': task.deadline},
      if (task.deadlineType != 'due_by') 'deadline_type': {'stringValue': task.deadlineType},
      if (task.isStarred) 'is_starred': {'booleanValue': true},
      if (task.starOrder != null) 'star_order': {'integerValue': task.starOrder.toString()},
    };
  }

  @visibleForTesting
  Task? taskFromFirestoreDoc(Map<String, dynamic> doc) {
    final fields = doc['fields'] as Map<String, dynamic>?;
    if (fields == null) return null;

    // Extract sync_id from document name (last path segment)
    final name = doc['name'] as String? ?? '';
    final syncId = name.split('/').last;

    // Validate and truncate field sizes to prevent oversized remote data
    final rawName = _stringField(fields, 'name') ?? '';
    final name2 = rawName.length > 500 ? rawName.substring(0, 500) : rawName;
    final rawUrl = _stringField(fields, 'url');
    final url = rawUrl != null && rawUrl.length <= 2048 ? rawUrl : null;
    final rawRepeat = _stringField(fields, 'repeat_interval');
    final repeatInterval = rawRepeat != null && rawRepeat.length <= 50 ? rawRepeat : null;

    return Task(
      name: name2,
      createdAt: _intField(fields, 'created_at'),
      completedAt: _intFieldNullable(fields, 'completed_at'),
      startedAt: _intFieldNullable(fields, 'started_at'),
      url: url,
      skippedAt: _intFieldNullable(fields, 'skipped_at'),
      priority: _intField(fields, 'priority'),
      lastWorkedAt: _intFieldNullable(fields, 'last_worked_at'),
      repeatInterval: repeatInterval,
      nextDueAt: _intFieldNullable(fields, 'next_due_at'),
      syncId: syncId,
      updatedAt: _intFieldNullable(fields, 'updated_at'),
      syncStatus: 'synced',
      isSomeday: _boolField(fields, 'is_someday'),
      isScheduleOverride: _boolField(fields, 'is_schedule_override'),
      isInbox: _boolField(fields, 'is_inbox'),
      deadline: () {
        final raw = _stringField(fields, 'deadline');
        return raw != null && raw.length <= 10 ? raw : null;
      }(),
      deadlineType: _enumField(fields, 'deadline_type', _deadlineTypes, 'due_by'),
      isStarred: _boolField(fields, 'is_starred'),
      starOrder: _intFieldNullable(fields, 'star_order'),
    );
  }

  String? _stringField(Map<String, dynamic> fields, String key, {int? maxLength}) {
    final field = fields[key] as Map<String, dynamic>?;
    final val = field?['stringValue'] as String?;
    // SEC-fix INFO-12: reject oversized remote strings (defense-in-depth against
    // a corrupted/hostile Firestore document persisting oversized junk locally).
    // CR-fix M-54: an oversized value was cut to maxLength and used. A cut sync
    // id matches no task, so the row was stored pointing at nothing. Returning
    // null lets each caller's `!= null` check skip the row or use its default.
    if (val != null && maxLength != null && val.length > maxLength) {
      return null;
    }
    return val;
  }

  /// [_stringField] restricted to [allowed], with [fallback] for a missing,
  /// oversized or unknown value.
  String _enumField(
    Map<String, dynamic> fields,
    String key,
    Set<String> allowed,
    String fallback,
  ) {
    final val = _stringField(fields, key, maxLength: _maxTypeFieldLen);
    return val != null && allowed.contains(val) ? val : fallback;
  }

  static const _deadlineTypes = {'due_by', 'on'};
  static const _scheduleTypes = {'weekly'};

  int _intField(Map<String, dynamic> fields, String key) {
    final field = fields[key] as Map<String, dynamic>?;
    final val = field?['integerValue'];
    if (val is int) return val;
    if (val is String) return int.tryParse(val) ?? 0;
    return 0;
  }

  bool _boolField(Map<String, dynamic> fields, String key) {
    final field = fields[key] as Map<String, dynamic>?;
    return field?['booleanValue'] as bool? ?? false;
  }

  int? _intFieldNullable(Map<String, dynamic> fields, String key) {
    final field = fields[key] as Map<String, dynamic>?;
    if (field == null) return null;
    final val = field['integerValue'];
    if (val is int) return val;
    if (val is String) return int.tryParse(val);
    return null;
  }

  /// Soft-delete: PATCH (update) the document with the given fields
  /// (which should include deleted_at + updated_at). Uses the commit
  /// API with an update write so the doc is created-or-updated.
  ///
  /// [docPath] must be the RELATIVE document path (e.g.
  /// `users/{uid}/relationships/{docId}`) — NOT a full REST URL. This method
  /// prepends the `projects/.../documents/` resource prefix itself.
  Future<void> _softDelete(String docPath, String idToken, Map<String, dynamic> fields) async {
    final commitUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
    );
    final response = await _post(
      commitUrl,
      headers: _headers(idToken),
      body: json.encode({
        'writes': [
          {
            'update': {
              'name': 'projects/$_projectId/databases/(default)/documents/$docPath',
              'fields': fields,
            },
          },
        ],
      }),
    );
    if (response.statusCode != 200) {
      throw FirestoreException('Soft-delete failed ($docPath): ${response.statusCode} ${response.body}');
    }
  }

  /// Hard-deletes tombstoned documents older than [maxAge] from a collection.
  /// Called on app startup (full pull) to clean up old tombstones.
  Future<void> cleanupTombstones(
    String uid,
    String idToken,
    String collectionId,
    Duration maxAge,
  ) async {
    final cutoff = DateTime.now().subtract(maxAge).millisecondsSinceEpoch;
    // Query for documents where deleted_at exists and is older than cutoff.
    // Firestore REST doesn't support "field exists" directly, so we query
    // deleted_at > 0 AND deleted_at < cutoff (tombstones are always > 0).
    final queryUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents/users/$uid:runQuery',
    );
    final response = await _post(
      queryUrl,
      headers: _headers(idToken),
      body: json.encode({
        'structuredQuery': {
          'from': [{'collectionId': collectionId}],
          'where': {
            'compositeFilter': {
              'op': 'AND',
              'filters': [
                {
                  'fieldFilter': {
                    'field': {'fieldPath': 'deleted_at'},
                    'op': 'GREATER_THAN',
                    'value': {'integerValue': '0'},
                  },
                },
                {
                  'fieldFilter': {
                    'field': {'fieldPath': 'deleted_at'},
                    'op': 'LESS_THAN',
                    'value': {'integerValue': cutoff.toString()},
                  },
                },
              ],
            },
          },
          'select': {'fields': []}, // Only need doc names, not fields
        },
      }),
    );
    if (response.statusCode != 200) {
      // Tombstones that stay don't affect sync, so log and don't throw.
      debugLog('cleanupTombstones($collectionId): query failed '
          '(${response.statusCode}) ${response.body}');
      return;
    }
    final decoded = json.decode(response.body);
    if (decoded is! List) return;
    final writes = <Map<String, dynamic>>[];
    for (final result in decoded) {
      final doc = (result as Map<String, dynamic>)['document'] as Map<String, dynamic>?;
      if (doc == null) continue;
      final name = doc['name'] as String?;
      if (name == null) continue;
      writes.add({'delete': name});
    }
    if (writes.isEmpty) return;
    // Batch delete in chunks of 500
    final commitUrl = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$_projectId/databases/(default)/documents:commit',
    );
    for (var i = 0; i < writes.length; i += 500) {
      final batch = writes.skip(i).take(500).toList();
      final resp = await _post(
        commitUrl,
        headers: _headers(idToken),
        body: json.encode({'writes': batch}),
      );
      // CR-fix M-42: the batch delete result was never inspected, so a failed
      // tombstone purge was silent. Best-effort cleanup (we don't throw), but
      // log non-200 to aid diagnosis.
      if (resp.statusCode != 200) {
        debugLog('cleanupTombstones($collectionId): batch delete failed '
            '(${resp.statusCode})');
      }
    }
  }
}

class FirestoreException implements Exception {
  final String message;
  FirestoreException(this.message);
  @override
  String toString() => 'FirestoreException: $message';
}
