typedef HostImageFile = Object;

Future<List<int>> readImageFile(HostImageFile file, int limit) async =>
    throw UnsupportedError('Local image files are unavailable on this host');
