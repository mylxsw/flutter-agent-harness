import 'package:flutter_agent_harness/runtime.dart' show Json;

abstract interface class RemoteSession {
  Future<void> get ready;
  Future<dynamic> call(String method, [Json params = const {}]);
  Future<void> through(int cursor);
  void close();
}

typedef ConnectSession =
    RemoteSession Function(
      String sessionId,
      void Function(Json) onEvent,
      void Function(Object) onDisconnect,
    );
