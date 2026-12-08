import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../policy_host.dart' show digest;
import '../private_file.dart';
import '../runtime.dart' show Json, newId;
import '../src/graph_files.dart';

String externalKey(String namespace, String key) =>
    digest({'namespace': namespace, 'key': key});

Directory privateDirectory(Directory directory) {
  directory.createSync(recursive: true);
  if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
          FileSystemEntityType.directory ||
      Process.runSync('/bin/chmod', ['700', directory.path]).exitCode != 0) {
    throw const FileSystemException('Cannot secure external agent storage');
  }
  return Directory(directory.resolveSymbolicLinksSync());
}

Json? readExternalJson(File file) =>
    file.existsSync() ? jsonDecode(file.readAsStringSync()) as Json : null;

void writeExternalJson(File file, Json data) {
  final temp = File(p.join(file.parent.path, '.${newId()}.tmp'));
  try {
    temp.createSync(exclusive: true);
    restrictPrivateFile(temp);
    temp.writeAsStringSync(jsonEncode(data), flush: true);
    temp.renameSync(file.path);
    syncStorageDirectory(file.parent.path);
  } finally {
    if (temp.existsSync()) temp.deleteSync();
  }
}
