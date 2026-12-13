import 'dart:async';

import '../../runtime.dart';
import 'mcp_transport.dart';

class _Slot {
  Future<void> tail = Future.value();
  McpTransport? transport;
  String? fingerprint;

  Future<void> reset() async {
    final old = transport;
    transport = null;
    await old?.close();
  }
}

/// Serializes each source independently. Only pre-dispatch disconnections are
/// retryable. A lost response after tools/call must be reconciled by the host.
class McpConnectionManager {
  final _slots = <String, _Slot>{};
  bool _closed = false;

  Future<T> use<T>(
    String source,
    String fingerprint,
    ToolContext context,
    Future<McpTransport> Function() open,
    Future<T> Function(McpTransport) exchange,
  ) {
    if (_closed) throw ToolFailure('mcpDisconnected');
    final deadline = DateTime.now().add(
      Duration(
        milliseconds: (context.effectiveTimeoutMs ?? 5000).clamp(0, 5000),
      ),
    );
    final slot = _slots.putIfAbsent(source, _Slot.new);
    final result = slot.tail.then((_) async {
      for (var attempt = 0; ; attempt++) {
        var expired = false;
        void check() {
          if (_closed || expired || context.cancellation.cancelled)
            throw ToolFailure('cancelled');
          if (!DateTime.now().isBefore(deadline))
            throw ToolFailure('mcpTimeout');
        }

        check();
        if (slot.fingerprint != fingerprint || slot.transport?.closed == true)
          await slot.reset();
        check();
        var active = slot.transport;
        active?.beginExchange();
        Future<T> run() async {
          var client = slot.transport;
          if (client == null) {
            client = await open();
            if (_closed || expired || context.cancellation.cancelled) {
              await client.close();
              check();
            }
            active = slot.transport = client;
            slot.fingerprint = fingerprint;
            await client.initialize();
          }
          check();
          return exchange(client);
        }

        try {
          return await Future.any<T>([
            run(),
            context.cancellation.signal.then<T>(
              (_) => throw ToolFailure('cancelled'),
            ),
          ]).timeout(
            deadline.difference(DateTime.now()),
            onTimeout: () => throw ToolFailure('mcpTimeout'),
          );
        } catch (error) {
          expired = true;
          final dispatched = active?.dispatched == true;
          final failure = error is ToolFailure
              ? error
              : ToolFailure('mcpUnavailable');
          final disconnected = [
            'mcpDisconnected',
            'mcpUnavailable',
          ].contains(failure.reason);
          if (dispatched ||
              disconnected ||
              slot.transport?.protocol == null ||
              [
                'mcpTimeout',
                'cancelled',
                'mcpInvalidResponse',
                'mcpMessageTooLarge',
                'mcpHttpError',
              ].contains(failure.reason)) {
            await slot.reset();
          }
          if (dispatched) throw const EffectOutcomeUnknown('mcpOutcomeUnknown');
          if (error is HostFailure) rethrow;
          if (!disconnected || attempt >= 2) throw failure;
          await Future<void>.delayed(Duration(milliseconds: 50 << attempt));
        }
      }
    });
    slot.tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait(
      _slots.values.map((s) async {
        await s.reset();
        await s.tail;
      }),
    );
    _slots.clear();
  }
}
