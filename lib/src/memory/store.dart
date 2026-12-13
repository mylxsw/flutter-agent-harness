part of '../../memory.dart';

const _snapshotLimit = 4 * 1024 * 1024;

FileSystemEntityType _type(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false);

String _canonicalLocation(Directory directory) {
  final absolute = Directory(p.normalize(directory.absolute.path));
  var ancestor = absolute.parent;
  while (!ancestor.existsSync()) {
    if (_type(ancestor.path) != FileSystemEntityType.notFound ||
        ancestor.path == ancestor.parent.path) {
      throw ToolFailure('invalidMemoryLocation');
    }
    ancestor = ancestor.parent;
  }
  return p.normalize(
    p.join(
      ancestor.resolveSymbolicLinksSync(),
      p.relative(absolute.path, from: ancestor.path),
    ),
  );
}

String _privateRoot(MemoryHost host) {
  if (!Platform.isMacOS && !Platform.isLinux) {
    throw ToolFailure('memoryStorageUnavailable');
  }
  final path = host._location;
  final workspace = Platform.isMacOS
      ? host._fileRoot?.toLowerCase()
      : host._fileRoot;
  final target = Platform.isMacOS ? path.toLowerCase() : path;
  if (workspace != null &&
      (p.equals(workspace, target) || p.isWithin(target, workspace))) {
    throw ToolFailure('invalidMemoryLocation');
  }
  final parent = Directory(p.dirname(path));
  if (_type(path) == FileSystemEntityType.notFound) {
    // mkdtemp creates a mode 0700 directory. Publish it before writing data.
    parent.createSync(recursive: true);
    final staging = parent.createTempSync('.memory-');
    try {
      staging.renameSync(path);
    } on FileSystemException {
      if (_type(path) != FileSystemEntityType.directory) rethrow;
    } finally {
      if (staging.existsSync()) staging.deleteSync();
    }
  }
  if (_type(path) != FileSystemEntityType.directory ||
      FileStat.statSync(path).mode & 0x3f != 0) {
    throw ToolFailure('invalidMemoryLocation');
  }
  return path;
}

Future<T> _transaction<T>(
  MemoryHost host,
  T Function(_Snapshot) use, {
  required void Function() authorize,
  required PolicyGate policy,
}) async {
  // A first binding or pending grant recovery can change the policy
  // partition. Keep that identity stable through commit or rollback.
  final owner = await host._bindingLease?.open();
  try {
    if (owner != null) {
      final state = Transcript.fold(owner.rows);
      if (state.fileRoot != host._fileRoot ||
          Transcript.pendingGrants(state.events).isNotEmpty ||
          state.policyWorkspace() != host.workspace)
        throw ToolFailure('memoryDenied');
    }
    if (host._documents case final store?) {
      final key = (collection: 'memory', id: host._partition);
      ({T result, Json? replacement}) apply(Json? current) {
        final state = _Snapshot.decode(current, host._partition);
        final result = use(state);
        if (state.changed &&
            !state.fits(utf8.encode(jsonEncode(state.data)).length))
          throw ToolFailure('memoryCapacity');
        return (result: result, replacement: state.changed ? state.data : null);
      }

      if (policy is HarnessPolicy && policy.options.storedRules != null) {
        final rules = policy.options.storedRules!;
        ({T result, Json? replacement}) checked(Json? current, Json? locked) {
          policy.checkLockedRules(locked, authorize);
          return apply(current);
        }

        if (store is GuardedDocumentStore && identical(store, rules.store)) {
          return await store.transactGuarded<T>(key, rules.key, checked);
        }
        if (store is CoordinatedDocumentStore) {
          return await store.transactWithAuthority<T>(
            key,
            rules.store,
            rules.key,
            checked,
          );
        }
        throw ToolFailure('atomicMemoryAuthorizationRequired');
      }
      void Function()? release;
      try {
        return await store.transact<T>(key, (current) {
          // Enter after the memory lock, before the final policy read. A
          // backend may suspend after the callback but before its commit.
          if (policy is HarnessPolicy) release ??= policy.rules?.pin();
          authorize();
          return apply(current);
        });
      } finally {
        release?.call();
      }
    }
    final partition = Directory(p.join(_privateRoot(host), host._partition));
    if (_type(partition.path) == FileSystemEntityType.notFound) {
      partition.createSync();
    }
    if (_type(partition.path) != FileSystemEntityType.directory) {
      throw ToolFailure('invalidMemoryLocation');
    }
    int? lock;
    for (var attempt = 0; lock == null; attempt++) {
      try {
        lock = lockGraphDirectory(partition.path);
      } on SessionBusy {
        if (attempt == 50) throw ToolFailure('memoryBusy');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    try {
      T commit() {
        final snapshot = File(p.join(partition.path, 'snapshot.json'));
        final staging = File(p.join(partition.path, 'pending.json'));
        // An interrupted pre-rename write never becomes visible.
        final pendingType = _type(staging.path);
        if (pendingType == FileSystemEntityType.file) {
          staging.deleteSync();
        } else if (pendingType != FileSystemEntityType.notFound) {
          throw ToolFailure('memoryStorageUnavailable');
        }
        final state = _Snapshot.load(snapshot, host._partition);
        final result = use(state);
        if (state.changed) {
          final bytes = utf8.encode(jsonEncode(state.data));
          if (!state.fits(bytes.length)) throw ToolFailure('memoryCapacity');
          try {
            staging.writeAsBytesSync(bytes, flush: true);
            staging.renameSync(snapshot.path);
            syncLockedDirectory(lock!);
            syncStorageDirectory(partition.parent.path);
            syncStorageDirectory(partition.parent.parent.path);
          } finally {
            if (staging.existsSync()) staging.deleteSync();
          }
        }
        return result;
      }

      if (policy is HarnessPolicy && policy.options.storedRules != null) {
        // A response can be delayed after releasing the rules key. Perform
        // the synchronous read/rename inside its ownership window instead.
        final rules = policy.options.storedRules!;
        return await rules.store.transact<T>(rules.key, (current) {
          policy.checkLockedRules(current, authorize);
          return (result: commit(), replacement: null);
        });
      }
      final release = policy is HarnessPolicy ? policy.rules?.pin() : null;
      try {
        authorize();
        return commit();
      } finally {
        release?.call();
      }
    } finally {
      closeGraphLock(lock);
    }
  } on ToolFailure {
    rethrow;
  } on FileSystemException {
    throw ToolFailure('memoryStorageUnavailable');
  } on FormatException {
    throw ToolFailure('invalidMemorySnapshot');
  } on TypeError {
    throw ToolFailure('invalidMemorySnapshot');
  } catch (e) {
    if (host._documents == null) rethrow;
    throw HostFailure('memory', e);
  } finally {
    if (owner != null) await owner.close();
  }
}

class _Snapshot {
  final Json data;
  bool changed = false;

  _Snapshot(this.data);

  factory _Snapshot.load(File file, String partition) {
    final type = _type(file.path);
    if (type == FileSystemEntityType.notFound)
      return _Snapshot.decode(null, partition);
    if (type != FileSystemEntityType.file ||
        file.lengthSync() > _snapshotLimit) {
      throw const FormatException();
    }
    final data = jsonDecode(file.readAsStringSync()) as Json;
    return _Snapshot.decode(data, partition);
  }

  factory _Snapshot.decode(Json? data, String partition) {
    if (data == null) {
      return _Snapshot({
        'version': 1,
        'partition': partition,
        'key': newId(),
        'records': <String, dynamic>{},
        'receipts': <String, dynamic>{},
      });
    }
    if (data['version'] != 1 ||
        data['partition'] != partition ||
        !_memoryId.hasMatch(data['key'] as String) ||
        data['records'] is! Json ||
        data['receipts'] is! Json) {
      throw const FormatException();
    }
    return _Snapshot(data);
  }

  Json get _records => data['records'] as Json;
  Json get _receipts => data['receipts'] as Json;

  // Reserve room for each live record's final forget receipt so a full
  // partition can still forget the shortest supported value.
  bool fits(int bytes) =>
      bytes +
          512 *
              _records.values.where((row) => row['forgotten'] != true).length <=
      _snapshotLimit;

  Json? _live(String id) {
    final record = _records[id] as Json?;
    if (record == null || record['forgotten'] == true) return null;
    final parent = record['derivedFrom'] as Json?;
    if (parent != null) {
      final source = _records[parent['id']] as Json?;
      if (source == null ||
          source['forgotten'] == true ||
          source['revision'] != parent['revision']) {
        return null;
      }
    }
    return record;
  }

  void invalidateDerivatives() {
    for (final id in _records.keys.toList()) {
      final row = _records[id] as Json;
      if (row['derivedFrom'] != null && _live(id) == null) {
        _tombstone(row);
      }
    }
  }

  void _tombstone(Json prior) {
    final id = prior['id'] as String;
    _records[id] = {
      'id': id,
      'revision': (prior['revision'] as int) + 1,
      'forgotten': true,
    };
    changed = true;
  }

  Json apply(MemoryHost host, String name, Json args, String operation) {
    final id = args['id'] as String?;
    if (name == 'memory_recall') {
      final query = (args['query'] as String).toLowerCase();
      return {
        'status': 'ok',
        'matches': [
          for (final id in _records.keys)
            if (_live(id) case final row?)
              if ((row['text'] as String).toLowerCase().contains(query)) row,
        ].take(20).toList(),
      };
    }
    if (name == 'memory_replay') {
      final live = _live(id!);
      if (live == null || live['revision'] != args['revision']) {
        throw ToolFailure('memoryNotFound');
      }
      return {'status': 'ok', 'record': live};
    }

    final fingerprint = Hmac(sha256, utf8.encode(data['key'] as String))
        .convert(
          utf8.encode(
            graphJson({
              'name': name,
              'args': args,
              'role': host.role,
              'roleRevision': host.roleRevision,
            }),
          ),
        )
        .toString();
    if (_receipts[operation] case final Json receipt) {
      if (receipt['fingerprint'] != fingerprint) {
        throw ToolFailure('memoryOperationConflict');
      }
      return {...receipt['result'] as Json, 'duplicate': true};
    }
    final prior = id == null ? null : _live(id);
    if (id != null && prior == null) throw ToolFailure('memoryNotFound');
    if (prior != null && prior['revision'] != args['revision']) {
      throw ToolFailure('memoryRevisionConflict');
    }

    final artifact = name == 'memory_import'
        ? host._admitted[args['alias']]
        : null;
    if (name == 'memory_derive' && prior!['derivedFrom'] != null) {
      throw ToolFailure('invalidMemorySource');
    }
    final content = artifact?.$2 ?? args['text'] as String?;
    if (content != null &&
        (content.trim().isEmpty || utf8.encode(content).length > _textLimit)) {
      throw ToolFailure('invalidMemoryArguments');
    }

    final replace = name == 'memory_correct' || name == 'memory_forget';
    final key = replace ? id! : newId();
    final revision = replace ? (prior!['revision'] as int) + 1 : 1;
    final original = name == 'memory_correct'
        ? prior!['provenance'] as Json
        : null;
    final sourceArtifact = artifact?.$1.record ?? original?['artifact'];
    if (name == 'memory_forget') {
      _tombstone(prior!);
    } else {
      _records[key] = {
        'id': key,
        'revision': revision,
        'text': content,
        'provenance': {
          ...host._identity,
          ...host._source,
          'role': host.role,
          'roleRevision': host.roleRevision,
          'operation': operation,
          'toolVersion': host.tools[name]!.meta!.version,
          if (sourceArtifact != null) 'artifact': sourceArtifact,
          if (original != null && sourceArtifact != null)
            'source': original['source'] ?? original,
        },
        if (name == 'memory_derive')
          'derivedFrom': {'id': id, 'revision': prior!['revision']}
        else if (prior?['derivedFrom'] != null)
          'derivedFrom': prior!['derivedFrom'],
      };
    }
    invalidateDerivatives();
    final result = {'status': 'ok', 'id': key, 'revision': revision};
    _receipts[operation] = {'fingerprint': fingerprint, 'result': result};
    changed = true;
    return result;
  }
}
