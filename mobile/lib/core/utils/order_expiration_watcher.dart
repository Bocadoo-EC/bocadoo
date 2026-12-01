import 'dart:async';

import 'package:flutter/widgets.dart';

/// Observador reactivo de expiración de pedidos (`venceEn` / `horaLlegada`).
///
/// Escucha un [Stream.periodic] cada 15 segundos y eventos del ciclo de vida
/// de la app (`AppLifecycleState.resumed`). Cuando detecta una expiración
/// local o al volver del background, actualiza el estado local de inmediato y
/// dispara la recarga remota (`/v1/mis/pedidos` o `/v1/caja/pedidos`).
class OrderExpirationWatcher with WidgetsBindingObserver {
  OrderExpirationWatcher({
    required this.onLocalTick,
    required this.onRemoteSync,
    this.interval = const Duration(seconds: 15),
  });

  /// Ejecuta la validación local contra `venceEn`. Devuelve `true` si alguna
  /// orden expiró en este tick y requiere resincronización remota inmediata.
  final bool Function() onLocalTick;

  /// Refresca las órdenes desde el backend (`GET /v1/mis/pedidos` o `/v1/caja/pedidos`).
  final Future<void> Function() onRemoteSync;

  final Duration interval;

  StreamSubscription<void>? _tickSub;
  bool _started = false;
  bool _syncInFlight = false;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _tickSub = Stream<void>.periodic(interval).listen((_) {
      _handleTick();
    });
  }

  /// Fuerza una comprobación inmediata (por ejemplo tras cargar estado inicial).
  void checkNow({bool syncIfExpired = true}) {
    if (!_started) return;
    final expiredNow = onLocalTick();
    if (expiredNow && syncIfExpired) {
      unawaited(_runRemoteSync());
    }
  }

  void _handleTick() {
    if (!_started) return;
    final expiredNow = onLocalTick();
    if (expiredNow) {
      unawaited(_runRemoteSync());
    }
  }

  Future<void> _runRemoteSync() async {
    if (_syncInFlight || !_started) return;
    _syncInFlight = true;
    try {
      await onRemoteSync();
    } catch (_) {
      // Silencioso: el siguiente ciclo o el usuario podrá reintentar.
    } finally {
      _syncInFlight = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _started) {
      onLocalTick();
      unawaited(_runRemoteSync());
    }
  }

  void dispose() {
    if (!_started) return;
    _started = false;
    _tickSub?.cancel();
    _tickSub = null;
    WidgetsBinding.instance.removeObserver(this);
  }
}
