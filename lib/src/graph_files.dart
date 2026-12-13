import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../session.dart' show SessionBusy;

final _libc = DynamicLibrary.process();

final _open = _libc
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, int)
    >('open');
final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>(
  'close',
);
final _flock = _libc
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'flock',
    );
final _read = _libc
    .lookupFunction<
      IntPtr Function(Int32, Pointer<Uint8>, Size),
      int Function(int, Pointer<Uint8>, int)
    >('read');

const _darwinDirectory = 0x00100000;
const _darwinCloseOnExec = 0x01000000;
const _darwinNoFollowAny = 0x20000000;
const _linuxCloseOnExec = 0x80000;
// AArch64 overrides these two flags in its Linux UAPI fcntl.h.
final _linuxDirectoryFlags = switch (Abi.current()) {
  Abi.linuxArm64 => (directory: 0x4000, noFollow: 0x8000),
  _ => (directory: 0x10000, noFollow: 0x20000),
};

T _path<T>(String path, T Function(Pointer<Utf8>) use) {
  final encoded = path.toNativeUtf8();
  try {
    return use(encoded);
  } finally {
    malloc.free(encoded);
  }
}

/// POSIX Dart file locks are process-scoped. flock belongs to the opened
/// descriptor, so separately opened locks contend even within one process.
/// Windows continues to use SessionWriter's handle-scoped OS lock.
int? lockGraphDirectory(String path, {bool blocking = false}) {
  if (Platform.isWindows) return null;
  final flags = Platform.isMacOS
      ? _darwinDirectory | _darwinCloseOnExec | _darwinNoFollowAny
      : Platform.isLinux
      ? _linuxDirectoryFlags.directory |
            _linuxCloseOnExec |
            _linuxDirectoryFlags.noFollow
      : throw const FormatException('Graph coordinator locking is unavailable');
  final fd = _path(
    Directory(path).resolveSymbolicLinksSync(),
    (name) => _open(name, flags),
  );
  if (fd < 0)
    throw const FileSystemException('Cannot open graph lock directory');
  const lockExclusiveNonblocking = 2 | 4;
  if (_flock(fd, blocking ? 2 : lockExclusiveNonblocking) != 0) {
    _close(fd);
    throw SessionBusy();
  }
  return fd;
}

void closeGraphLock(int fd) => _close(fd);

final _fsync = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>(
  'fsync',
);

void syncLockedDirectory(int fd) {
  if (_fsync(fd) != 0) {
    throw const FileSystemException('Cannot sync locked directory');
  }
}

void syncStorageDirectory(String path) {
  final flags = Platform.isMacOS
      ? _darwinDirectory | _darwinCloseOnExec | _darwinNoFollowAny
      : _linuxDirectoryFlags.directory |
            _linuxCloseOnExec |
            _linuxDirectoryFlags.noFollow;
  final fd = _path(path, (name) => _open(name, flags));
  if (fd < 0) {
    throw const FileSystemException('Cannot open storage directory');
  }
  try {
    syncLockedDirectory(fd);
  } finally {
    _close(fd);
  }
}

bool get supportsSnapshotCapture =>
    Platform.isMacOS ||
    Platform.isLinux &&
        (Abi.current() == Abi.linuxX64 || Abi.current() == Abi.linuxArm64);

/// The manifest and snapshot sources are opened relative to the same directory
/// descriptor. Verification and all reads use each opened file descriptor.
class GraphCapture {
  final int _root;
  GraphCapture._(this._root);

  static GraphCapture open(File manifest) {
    if (!supportsSnapshotCapture) {
      throw const FormatException(
        'Secure graph snapshot capture is unavailable',
      );
    }
    // The operator supplies the package location. Once opened, the directory
    // is pinned even if that location is subsequently renamed or replaced.
    final root = manifest.absolute.parent.resolveSymbolicLinksSync();
    final fd = _path(root, _openRoot);
    if (fd < 0)
      throw const FormatException(
        'Cannot securely open graph manifest directory',
      );
    return GraphCapture._(fd);
  }

  Uint8List read(String relative, int limit) {
    if (relative.contains('\x00') ||
        relative
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Invalid relative graph input');
    }
    final fd = _path(relative, (name) => _openRelative(_root, name));
    if (fd < 0)
      throw FormatException('Cannot securely open graph input: $relative');
    try {
      if (!(Platform.isMacOS ? _darwinRegular(fd) : _linuxRegular(fd))) {
        throw FormatException('Graph input must be a regular file: $relative');
      }
      final buffer = malloc<Uint8>(limit + 1);
      try {
        var size = 0;
        while (size <= limit) {
          final count = _read(fd, buffer + size, limit + 1 - size);
          if (count < 0)
            throw FormatException('Cannot read graph input: $relative');
          if (count == 0) return Uint8List.fromList(buffer.asTypedList(size));
          size += count;
        }
        throw const FormatException('Graph file exceeds size limit');
      } finally {
        malloc.free(buffer);
      }
    } finally {
      _close(fd);
    }
  }

  void close() => _close(_root);
}

int _openRoot(Pointer<Utf8> name) {
  if (Platform.isMacOS) {
    return _open(
      name,
      _darwinDirectory | _darwinCloseOnExec | _darwinNoFollowAny,
    );
  }
  // The canonical absolute root itself must also reject symlinks in all
  // components. RESOLVE_BENEATH is used for relative inputs below.
  return _linuxOpen(
    -100,
    name,
    _linuxDirectoryFlags.directory | _linuxCloseOnExec,
    0x04,
  );
}

int _openRelative(int root, Pointer<Utf8> name) {
  if (Platform.isMacOS) {
    // O_NOFOLLOW_ANY applies to every component in this single rooted lookup.
    const nonblockingNoTty = 0x00000004 | 0x00020000;
    return _darwinOpenAt(
      root,
      name,
      _darwinNoFollowAny | _darwinCloseOnExec | nonblockingNoTty,
    );
  }
  const nonblockingNoTty = 0x800 | 0x100;
  const beneathNoSymlinks = 0x08 | 0x04;
  return _linuxOpen(
    root,
    name,
    _linuxCloseOnExec | nonblockingNoTty,
    beneathNoSymlinks,
  );
}

final _darwinOpenAt = _libc
    .lookupFunction<
      Int32 Function(Int32, Pointer<Utf8>, Int32),
      int Function(int, Pointer<Utf8>, int)
    >('openat');

final class _OpenHow extends Struct {
  @Uint64()
  external int flags;
  @Uint64()
  external int mode;
  @Uint64()
  external int resolve;
}

final _syscallOpenAt = _libc
    .lookupFunction<
      Long Function(
        Long,
        VarArgs<(Int32, Pointer<Utf8>, Pointer<_OpenHow>, Size)>,
      ),
      int Function(int, int, Pointer<Utf8>, Pointer<_OpenHow>, int)
    >('syscall');

int _linuxOpen(int root, Pointer<Utf8> name, int flags, int resolve) {
  final how = calloc<_OpenHow>();
  try {
    how.ref
      ..flags = flags
      ..resolve = resolve;
    // Linux x64 and arm64 assign syscall number 437 to openat2.
    return _syscallOpenAt(437, root, name, how, sizeOf<_OpenHow>());
  } finally {
    calloc.free(how);
  }
}

final _statx = _libc
    .lookupFunction<
      Int32 Function(Int32, Pointer<Utf8>, Int32, Uint32, Pointer<Uint8>),
      int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
    >('statx');

bool _linuxRegular(int fd) => _path('', (empty) {
  const atEmptyPath = 0x1000, statxType = 1;
  // Linux statx uses a fixed 256-byte UAPI layout. stx_mask starts at 0
  // and stx_mode is a 16-bit field at offset 28 on both supported ABIs.
  final stat = calloc<Uint8>(256);
  try {
    return _statx(fd, empty, atEmptyPath, statxType, stat) == 0 &&
        stat.cast<Uint32>().value & statxType != 0 &&
        (stat + 28).cast<Uint16>().value & 0xf000 == 0x8000;
  } finally {
    calloc.free(stat);
  }
});

final class _DarwinAttributes extends Struct {
  @Uint16()
  external int bitmapCount;
  @Uint16()
  external int reserved;
  @Uint32()
  external int common;
  @Uint32()
  external int volume;
  @Uint32()
  external int directory;
  @Uint32()
  external int file;
  @Uint32()
  external int fork;
}

final _fgetattrlist = _libc
    .lookupFunction<
      Int32 Function(
        Int32,
        Pointer<_DarwinAttributes>,
        Pointer<Uint32>,
        Size,
        UnsignedLong,
      ),
      int Function(int, Pointer<_DarwinAttributes>, Pointer<Uint32>, int, int)
    >('fgetattrlist');

bool _darwinRegular(int fd) {
  final attributes = calloc<_DarwinAttributes>();
  final buffer = calloc<Uint32>(2);
  try {
    attributes.ref
      ..bitmapCount = 5
      ..common = 0x00000008; // ATTR_CMN_OBJTYPE.
    return _fgetattrlist(fd, attributes, buffer, 8, 0) == 0 &&
        buffer[0] == 8 &&
        buffer[1] == 1; // VREG.
  } finally {
    calloc.free(buffer);
    calloc.free(attributes);
  }
}
