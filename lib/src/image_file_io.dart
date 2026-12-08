import 'dart:io';

typedef HostImageFile = File;

Future<List<int>> readImageFile(HostImageFile file, int limit) async {
  if (await FileSystemEntity.type(file.path) != FileSystemEntityType.file) {
    throw const FormatException('Expected a local image file');
  }
  final handle = await file.open();
  try {
    return await handle.read(limit);
  } finally {
    await handle.close();
  }
}
