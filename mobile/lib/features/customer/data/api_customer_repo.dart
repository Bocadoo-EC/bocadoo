import 'dart:async';

import 'package:dio/dio.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/analytics/events_service.dart';
import '../../../core/config/support_config.dart';
import '../../../core/contracts/models.dart';
import '../../../core/contracts/repositories.dart';
import '../../../core/location/location_service.dart';
import '../../../core/network/api_client.dart';
import '../../../core/network/api_config.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/network/deferred_commit.dart';
import '../../../core/network/idempotency.dart';
import '../../../core/session/session_notifier.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/utils/restaurant_schedule_store.dart';
import 'local_customer_cache.dart';
import 'pase_events_stream.dart';

/// Implementación real de [ICustomerRepository] conectada a la API v1 de Bocadoo.
class ApiCustomerRepository implements ICustomerRepository {
  ApiCustomerRepository({
    required ApiClient apiClient,
    this._session,
    LocalCustomerCache? passCache,
    LocalProfileStore? profileStore,
    DeferredCommit? deferredCommit,
  }) : _api = apiClient,
       _passCache = passCache ?? LocalCustomerCache(),
       _profileStore = profileStore ?? LocalProfileStore(),
       _deferredCommit =
           deferredCommit ?? DeferredCommit(delay: const Duration(seconds: 11));

  final ApiClient _api;
  final SessionNotifier? _session;
  final LocalCustomerCache _passCache;
  final LocalProfileStore _profileStore;
  final DeferredCommit _deferredCommit;
  final IdempotencyStore _idempotency = IdempotencyStore();

  final Map<String, Restaurant> _restaurantCache = {};
  final Map<String, bool> _todayMenuPublishedByRest = {};
  final Map<String, MenuAvailabilityState> _todayMenuAvailabilityByRest = {};
  final Map<String, String> _slugById = {};
  final Map<String, String> _restaurantByPassId = {};
  final Map<String, List<PlanTemplate>> _plansByRestaurantCache = {};
  final Map<String, PlanTemplate> _planCache = {};
  final Map<String, List<String>> _planIncludesByName = {};
  final Map<String, String> _orderIdByNumber = {};
  final Map<String, String> _estimatedArrivalByOrderNumber = {};
  final Map<String, String> _tableRestaurantIdById = {};

  /// ID del restaurante asociado a una mesa compartida cargada desde backend.
  String? restaurantIdForTable(String tableId) =>
      _tableRestaurantIdById[tableId];

  /// Verifica si un instante UTC/local pertenece al día calendario actual en Ecuador (UTC-5).
  static bool _isTodayEcuador(DateTime? dt) {
    if (dt == null) return true;
    final ec = dt.toUtc().subtract(const Duration(hours: 5));
    final today = EcuadorTime.now();
    return ec.year == today.year &&
        ec.month == today.month &&
        ec.day == today.day;
  }

  final Map<String, ({int partySize, bool takeaway})> _tablePrefsById = {};
  final Map<String, int> _tableTotalCentsById = {};
  final Set<String> _flashOrderNumbers = {};

  /// Último total cotizado conocido para una mesa grupal (`cotizacion.saldoPorCobrarCentavos`).
  int? cachedTableTotalCents(String tableId) => _tableTotalCentsById[tableId];

  /// `true` si el pedido contiene una oferta flash (`almuerzo.ofertaId` / `ofertas[]`).
  bool isFlashOfferOrder(String orderNumber) =>
      _flashOrderNumbers.contains(orderNumber);

  /// Ítems reales incluidos en un plan (`incluye[]` de `/restaurantes/:slug`).
  List<String> planIncludesFor(String planName) =>
      _planIncludesByName[planName] ?? const [];

  /// Último estado conocido de publicación del menú de hoy por `restaurantId`.
  bool? cachedTodayMenuPublished(String restaurantId) =>
      _todayMenuPublishedByRest[restaurantId];

  /// Último estado de disponibilidad del menú de hoy (`sinPublicar` / `disponible` / `agotadoTotal`).
  MenuAvailabilityState? cachedTodayMenuAvailability(String restaurantId) =>
      _todayMenuAvailabilityByRest[restaurantId];

  List<Map<String, dynamic>>? _sellosCache;
  DateTime? _sellosCacheAt;
  LatLng? _cachedUserPosition;
  bool _positionResolved = false;
  String? _pendingPlanId;

  // ---------------------------------------------------------------------------
  // C1 · Pase, QR rotativo y caché offline
  // ---------------------------------------------------------------------------

  @override
  Future<List<CustomerPass>> getActivePasses({String? userId}) async {
    final data = await guard(() => _api.getMap('${ApiConfig.v1}/pase'));
    final usuario = _asMap(data['usuario']);
    final locales = _asListOfMaps(data['locales']);

    final uid = (usuario['id'] ?? _session?.userId ?? userId ?? '').toString();
    final studentName = (usuario['nombre'] ?? _session?.userName ?? 'Comensal')
        .toString();

    final passes = <CustomerPass>[];
    for (final local in locales) {
      final rest = _asMap(local['restaurante']);
      final restId = (rest['id'] ?? '').toString();
      final restName = (rest['nombre'] ?? '').toString();
      final slug = (rest['slug'] ?? '').toString();
      if (restId.isNotEmpty && slug.isNotEmpty) {
        _slugById[restId] = slug;
      }
      if (restId.isNotEmpty && local['menuHoyPublicado'] is bool) {
        final published = local['menuHoyPublicado'] as bool;
        _todayMenuPublishedByRest[restId] = published;
        if (!published) {
          _todayMenuAvailabilityByRest[restId] =
              MenuAvailabilityState.sinPublicar;
        } else if (_todayMenuAvailabilityByRest[restId] ==
                MenuAvailabilityState.sinPublicar ||
            !_todayMenuAvailabilityByRest.containsKey(restId)) {
          _todayMenuAvailabilityByRest[restId] =
              MenuAvailabilityState.disponible;
        }
      }

      final planes = _asListOfMaps(local['planes']);
      if (planes.isEmpty) continue;

      final localQr =
          (local['codigoQr'] ?? local['qr'] ?? data['codigoQr'] ?? data['qr'])
              ?.toString()
              .trim();
      final resolvedQrToken = (localQr != null && localQr.isNotEmpty)
          ? localQr
          : null;

      final localRemaining = _asInt(local['almuerzosDisponibles']);
      final hasPerPlanRemaining = planes.any(
        (p) => p['almuerzosRestantes'] != null,
      );

      if (hasPerPlanRemaining) {
        final activePlans = planes
            .where((p) => (_asInt(p['almuerzosRestantes']) ?? 0) > 0)
            .toList();
        final sourcePlans = activePlans.isNotEmpty ? activePlans : planes;
        var sumRemaining = 0;
        var sumTotals = 0;
        DateTime? earliestExpiry;
        int? minDaysLeft;
        final primaryPlan = sourcePlans.first;
        for (final plan in sourcePlans) {
          final passId = (plan['id'] ?? '').toString();
          if (passId.isNotEmpty && restId.isNotEmpty) {
            _restaurantByPassId[passId] = restId;
          }
          final rem = _asInt(plan['almuerzosRestantes']) ?? 0;
          final rawTotal = _asInt(plan['almuerzosTotales']) ?? rem;
          sumRemaining += rem;
          sumTotals += rawTotal >= rem ? rawTotal : rem;
          final dLeft = _asInt(plan['diasParaVencer']);
          if (dLeft != null && (minDaysLeft == null || dLeft < minDaysLeft)) {
            minDaysLeft = dLeft;
          }
          final exp =
              _parseEndOfDayEcuador(plan['venceEl']?.toString()) ??
              DateTime.now().add(Duration(days: dLeft ?? 0));
          if (earliestExpiry == null || exp.isBefore(earliestExpiry)) {
            earliestExpiry = exp;
          }
        }
        final remaining = sumRemaining;
        final safeTotal = sumTotals >= remaining ? sumTotals : remaining;
        final expiresAt =
            earliestExpiry ??
            DateTime.now().add(Duration(days: minDaysLeft ?? 0));
        final status = _computePassStatus(
          remaining: remaining,
          daysLeft: minDaysLeft,
          expiresAt: expiresAt,
        );

        passes.add(
          CustomerPass(
            id: (primaryPlan['id'] ?? '').toString(),
            userId: uid,
            studentName: studentName,
            planName: sourcePlans.length > 1
                ? 'Plan consolidado (${sourcePlans.length})'
                : (primaryPlan['nombre'] ?? 'Plan de almuerzos').toString(),
            totalLunches: safeTotal > 0 ? safeTotal : remaining,
            remainingLunches: remaining,
            expiresAt: expiresAt,
            status: status,
            restaurantId: restId,
            restaurantName: restName,
            avatarUrl: rest['logoUrl']?.toString(),
            qrToken: resolvedQrToken,
          ),
        );
      } else {
        final first = planes.first;
        final passId = (first['id'] ?? '').toString();
        if (passId.isNotEmpty && restId.isNotEmpty) {
          _restaurantByPassId[passId] = restId;
        }
        final remaining = localRemaining ?? 0;
        final sumTotals = planes.fold<int>(
          0,
          (sum, p) => sum + (_asInt(p['almuerzosTotales']) ?? 0),
        );
        final safeTotal = sumTotals >= remaining ? sumTotals : remaining;
        final daysLeft = _asInt(first['diasParaVencer']);
        final expiresAt =
            _parseEndOfDayEcuador(first['venceEl']?.toString()) ??
            DateTime.now().add(Duration(days: daysLeft ?? 0));

        final status = _computePassStatus(
          remaining: remaining,
          daysLeft: daysLeft,
          expiresAt: expiresAt,
        );

        passes.add(
          CustomerPass(
            id: passId,
            userId: uid,
            studentName: studentName,
            planName: (first['nombre'] ?? 'Plan de almuerzos').toString(),
            totalLunches: safeTotal > 0 ? safeTotal : remaining,
            remainingLunches: remaining,
            expiresAt: expiresAt,
            status: status,
            restaurantId: restId,
            restaurantName: restName,
            avatarUrl: rest['logoUrl']?.toString(),
            qrToken: resolvedQrToken,
          ),
        );
      }
    }

    final consolidated = _consolidatePasses(passes);
    if (consolidated.isNotEmpty) {
      await saveCachedPass(consolidated.first);
    } else {
      await _passCache.clear();
    }
    return consolidated;
  }

  /// Agrupa planes vigentes del mismo restaurante usando `restaurantId` (si no está
  /// vacío) y como respaldo/alias `restaurantName.trim().toLowerCase()`, sumando
  /// almuerzos restantes y conservando el vencimiento más próximo.
  List<CustomerPass> _consolidatePasses(List<CustomerPass> raw) {
    if (raw.length <= 1) return raw;
    final groups = <String, List<CustomerPass>>{};
    final idToKey = <String, String>{};
    final nameToKey = <String, String>{};

    for (final p in raw) {
      final normId = p.restaurantId.trim().toLowerCase();
      final normName = p.restaurantName.trim().toLowerCase();
      final existingKey = (normId.isNotEmpty ? idToKey[normId] : null) ??
          (normName.isNotEmpty ? nameToKey[normName] : null);
      final key = existingKey ??
          (normId.isNotEmpty
              ? 'id:$normId'
              : (normName.isNotEmpty ? 'name:$normName' : 'pass:${p.id}'));
      if (normId.isNotEmpty) idToKey[normId] = key;
      if (normName.isNotEmpty) nameToKey[normName] = key;
      groups.putIfAbsent(key, () => <CustomerPass>[]).add(p);
    }

    final result = <CustomerPass>[];
    for (final list in groups.values) {
      if (list.length == 1) {
        result.add(list.first);
        continue;
      }
      final activeOnes = list
          .where((p) => p.remainingLunches > 0 && !p.isExpired)
          .toList();
      final source = activeOnes.isNotEmpty ? activeOnes : list;
      var sumRem = 0;
      var sumTot = 0;
      DateTime earliest = source.first.expiresAt;
      String? qrToken;
      String? avatarUrl;
      String resolvedRestId = source.first.restaurantId;
      for (final p in source) {
        sumRem += p.remainingLunches;
        sumTot += p.totalLunches;
        if (p.expiresAt.isBefore(earliest)) earliest = p.expiresAt;
        if ((qrToken == null || qrToken.isEmpty) &&
            p.qrToken != null &&
            p.qrToken!.isNotEmpty) {
          qrToken = p.qrToken;
        }
        if ((avatarUrl == null || avatarUrl.isEmpty) &&
            p.avatarUrl != null &&
            p.avatarUrl!.isNotEmpty) {
          avatarUrl = p.avatarUrl;
        }
        if (resolvedRestId.trim().isEmpty && p.restaurantId.trim().isNotEmpty) {
          resolvedRestId = p.restaurantId;
        }
      }
      final primary = source.first;
      result.add(
        CustomerPass(
          id: primary.id,
          userId: primary.userId,
          studentName: primary.studentName,
          studentCareer: primary.studentCareer,
          planName: 'Plan consolidado (${source.length})',
          totalLunches: sumTot >= sumRem ? sumTot : sumRem,
          remainingLunches: sumRem,
          expiresAt: earliest,
          status: _computePassStatus(
            remaining: sumRem,
            daysLeft: null,
            expiresAt: earliest,
          ),
          restaurantId: resolvedRestId,
          restaurantName: primary.restaurantName,
          avatarUrl: avatarUrl,
          qrToken: qrToken,
        ),
      );
    }
    return result;
  }

  @override
  Future<CustomerPass> getActivePass({String? userId}) async {
    final passes = await getActivePasses(userId: userId);
    if (passes.isNotEmpty) return passes.first;
    final cached = await getCachedPass();
    if (cached != null) return cached;
    throw ApiException(status: 404, code: 'PASE_NO_ENCONTRADO');
  }

  Future<void> clearCachedPass() => _passCache.clear();

  @override
  Future<CustomerPass?> getCachedPass() async {
    final pass = await _passCache.getPass();
    final sessionUid = _session?.userId;
    if (pass != null &&
        sessionUid != null &&
        sessionUid.isNotEmpty &&
        pass.userId.isNotEmpty &&
        pass.userId != sessionUid) {
      await _passCache.clear();
      return null;
    }
    if (pass != null && pass.id.isNotEmpty && pass.restaurantId.isNotEmpty) {
      _restaurantByPassId[pass.id] = pass.restaurantId;
    }
    return pass;
  }

  @override
  Future<void> saveCachedPass(CustomerPass pass) {
    if (pass.id.isNotEmpty && pass.restaurantId.isNotEmpty) {
      _restaurantByPassId[pass.id] = pass.restaurantId;
    }
    return _passCache.savePass(pass);
  }

  /// Abre el stream SSE `GET /v1/pase/eventos` autenticado con Bearer.
  Future<Stream<PaseSseEvent>> connectPaseEvents({
    CancelToken? cancelToken,
  }) async {
    final response = await guard(
      () => _api.openSseStream(
        '${ApiConfig.v1}/pase/eventos',
        cancelToken: cancelToken,
      ),
    );
    final body = response.data;
    if (body == null) {
      return const Stream<PaseSseEvent>.empty();
    }
    return parsePaseSseStream(body.stream);
  }

  /// Renueva el par de tokens (`POST /v1/auth/refresh`) cuando SSE emite `TOKEN_VENCIDO`.
  Future<bool> refreshAuthSession() => _api.refreshSession();

  // ---------------------------------------------------------------------------
  // C1 · Sellos y mesa activa
  // ---------------------------------------------------------------------------

  @override
  Future<StampCard?> getStampCard(String restaurantId) async {
    final now = DateTime.now();
    final cacheValid =
        _sellosCache != null &&
        _sellosCacheAt != null &&
        now.difference(_sellosCacheAt!) < const Duration(seconds: 3);

    final list = cacheValid
        ? _sellosCache!
        : _asListOfMaps(
            await guard(() => _api.getList('${ApiConfig.v1}/mis/sellos')),
          );
    _sellosCache = list;
    _sellosCacheAt = now;

    for (final item in list) {
      final rest = _asMap(item['restaurante']);
      if ((rest['id'] ?? '').toString() != restaurantId) continue;
      final active = item['activa'] == true;
      final rewards = _asInt(item['premiosDisponibles']) ?? 0;
      if (!active && rewards <= 0) return null;
      final cardName = (item['nombre'] ?? '').toString().trim();
      return StampCard(
        restaurantId: restaurantId,
        name: cardName.isEmpty ? 'Tarjeta de sellos' : cardName,
        current: _asInt(item['sellos']) ?? 0,
        goal: (_asInt(item['meta']) ?? 10).clamp(1, 100),
        reward: (item['premio'] ?? 'Almuerzo gratis').toString(),
        rewardsAvailable: rewards,
      );
    }
    return null;
  }

  @override
  Future<bool> claimReward(String restaurantId) async {
    // El cajero valida el premio directamente al escanear el pase en caja (E3).
    return false;
  }

  @override
  Future<ActiveTable?> getActiveTable() async {
    final list = _asListOfMaps(
      await guard(() => _api.getList('${ApiConfig.v1}/mis/mesas')),
    );
    for (final item in list) {
      final estado = (item['estado'] ?? '').toString().toUpperCase();
      if (estado == 'FINALIZADA' ||
          estado == 'CANCELADA' ||
          estado == 'EXPIRADA') {
        continue;
      }
      final id = (item['id'] ?? '').toString();
      final rest = _asMap(item['restaurante']);
      final restId = (rest['id'] ?? '').toString();
      if (id.isNotEmpty && restId.isNotEmpty) {
        _tableRestaurantIdById[id] = restId;
      }
      final hora = DateTime.tryParse((item['horaLlegada'] ?? '').toString());
      final creado = DateTime.tryParse((item['creadoEn'] ?? '').toString());
      final isFromPreviousDay =
          (hora != null && !_isTodayEcuador(hora)) ||
          (creado != null && !_isTodayEcuador(creado));
      final menuAvail = restId.isNotEmpty
          ? cachedTodayMenuAvailability(restId)
          : null;
      final isMenuUnpublishedToday =
          menuAvail == MenuAvailabilityState.sinPublicar;

      // Regla de corte diario y menú publicado: si la mesa no se cobró el día
      // en que se creó o el dueño aún no ha publicado el menú de hoy, se cancela
      // y elimina automáticamente.
      if (isFromPreviousDay || isMenuUnpublishedToday) {
        if (id.isNotEmpty) {
          unawaited(cancelSharedTable(id).catchError((_) {}));
        }
        continue;
      }

      final miembros = _asListOfMaps(item['miembros']);
      final cot = _parseCotizacion(item['cotizacion']);
      if (cot != null && id.isNotEmpty) {
        _tableTotalCentsById[id] = cot.saldoPorCobrarCentavos;
      } else if (id.isNotEmpty && item['totalCentavos'] != null) {
        final rawTotal = _asInt(item['totalCentavos']);
        if (rawTotal != null) _tableTotalCentsById[id] = rawTotal;
      }
      return ActiveTable(
        id: id,
        restaurantName: (rest['nombre'] ?? '').toString(),
        time: _formatEcuadorTime(hora),
        membersCount: miembros.length,
        url: 'BCD-MESA-$id',
      );
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // C1 / C4 · Actividad e historial de consumos
  // ---------------------------------------------------------------------------

  @override
  Future<List<ActivityItem>> getRecentActivity() async {
    final results = await Future.wait([
      guard(
        () => _api.getMap(
          '${ApiConfig.v1}/mis/consumos',
          query: const {'limit': 20},
        ),
      ).catchError((_) => <String, dynamic>{}),
      guard(
        () => _api.getMap(
          '${ApiConfig.v1}/mis/pedidos',
          query: const {'limit': 20},
        ),
      ).catchError((_) => <String, dynamic>{}),
    ]);

    final consumosRaw = _asListOfMaps(results[0]['items']);
    final pedidosRaw = _asListOfMaps(results[1]['items']);

    final merged = <({DateTime sortAt, ActivityItem item})>[];
    final consumoAnchors = <({String restKey, DateTime at})>[];

    for (final c in consumosRaw) {
      final rest = _asMap(c['restaurante']);
      final restKey = ((rest['id'] ?? rest['nombre']) ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final dt =
          DateTime.tryParse((c['fecha'] ?? c['creadoEn'] ?? '').toString())
              ?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      if (restKey.isNotEmpty) {
        consumoAnchors.add((restKey: restKey, at: dt));
      }
      merged.add((sortAt: dt, item: _mapConsumoToActivity(c)));
    }

    for (final p in pedidosRaw) {
      final estado = (p['estado'] ?? '').toString().toUpperCase();
      final isCompleted =
          estado == 'CANJEADA' ||
          estado == 'SERVIDA' ||
          estado == 'ENTREGADA' ||
          estado == 'FINALIZADA';
      if (!isCompleted) continue;

      final rest = _asMap(p['restaurante']);
      final restId = (rest['id'] ?? '').toString().trim().toLowerCase();
      final restName = (rest['nombre'] ?? '').toString().trim();
      final restKey = restId.isNotEmpty ? restId : restName.toLowerCase();
      final cotizacion = _parseCotizacion(p['cotizacion']);
      final planCreditsUsed = cotizacion?.planCreditsUsed ?? 0;
      final paidCents = cotizacion?.saldoPorCobrarCentavos ?? 0;

      final rawTs = (p['canjeadoEn'] ?? p['servidoEn'] ?? p['creadoEn'] ?? '')
          .toString();
      final dt =
          DateTime.tryParse(rawTs)?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

      // Si el pedido fue 100% cubierto por plan y ya vino su consumo en /mis/consumos, no duplicar.
      final hasMatchingConsumo =
          planCreditsUsed > 0 &&
          paidCents <= 0 &&
          consumoAnchors.any(
            (a) =>
                a.restKey == restKey &&
                a.at.difference(dt).inMinutes.abs() <= 3,
          );
      if (hasMatchingConsumo) continue;

      merged.add((sortAt: dt, item: _mapPedidoToActivity(p, dt)));
    }

    merged.sort((a, b) => b.sortAt.compareTo(a.sortAt));
    return [for (final entry in merged.take(20)) entry.item];
  }

  @override
  Future<List<ConsumptionRecord>> getConsumptionHistory(String passId) async {
    final restId = _restaurantByPassId[passId];
    final data = await guard(
      () => _api.getMap(
        '${ApiConfig.v1}/mis/consumos',
        query: {
          'limit': 50,
          if (restId != null && restId.isNotEmpty) 'restaurante': restId,
        },
      ),
    );
    final items = _asListOfMaps(data['items']);
    return [for (final item in items) _mapConsumoToRecord(item, passId)];
  }

  // ---------------------------------------------------------------------------
  // C2 / C3 / C11 · Restaurantes, menús, planes y ofertas
  // ---------------------------------------------------------------------------

  @override
  Future<List<Restaurant>> getRestaurants({
    String? query,
    String? category,
  }) async {
    final posFuture = _resolveUserPosition().timeout(
      const Duration(seconds: 3),
      onTimeout: () => _cachedUserPosition,
    );
    final allRaw = <Map<String, dynamic>>[];
    String? cursor;
    var pages = 0;

    do {
      final res = await guard(
        () => _api.getMap(
          '${ApiConfig.v1}/restaurantes',
          auth: false,
          query: {
            'limit': 50,
            if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
            if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
          },
        ),
      );
      allRaw.addAll(_asListOfMaps(res['items']));
      cursor = res['nextCursor']?.toString();
      pages++;
    } while (cursor != null && cursor.isNotEmpty && pages < 10);

    final userPos = await posFuture;

    final mapped = <Restaurant>[];
    for (final item in allRaw) {
      if (_isQaTestRestaurant(item)) continue;
      final r = _mapCardToRestaurant(item, userPos);
      mapped.add(r);
    }

    mapped.sort((a, b) {
      if (a.hasLocation != b.hasLocation) {
        return a.hasLocation ? -1 : 1;
      }
      return a.resolvedMeters.compareTo(b.resolvedMeters);
    });

    if (category != null && category.isNotEmpty && category != 'Todos') {
      final target = category.toLowerCase();
      final filtered = mapped
          .where((r) => r.categories.any((c) => c.toLowerCase() == target))
          .toList();
      eventsService.track(
        'comensal.vitrina_consultada',
        props: {
          'con_busqueda': query != null && query.trim().isNotEmpty,
          'filtro': target,
          'total': filtered.length,
        },
      );
      return filtered;
    }
    eventsService.track(
      'comensal.vitrina_consultada',
      props: {
        'con_busqueda': query != null && query.trim().isNotEmpty,
        'total': mapped.length,
      },
    );
    return mapped;
  }

  @override
  Future<Restaurant?> getRestaurantById(String id) async {
    var slug = _slugById[id];
    if (slug == null || slug.isEmpty) {
      await getRestaurants();
      slug = _slugById[id] ?? id;
    }

    try {
      final results = await Future.wait([
        guard(
          () => _api.getMap('${ApiConfig.v1}/restaurantes/$slug', auth: false),
        ),
        _fetchOffersSafe(slug),
      ]);

      final detail = results[0] as Map<String, dynamic>;
      final offersRaw = results[1] as List<Map<String, dynamic>>;
      final userPos = await _resolveUserPosition();
      final mapped = _mapDetailToRestaurant(detail, offersRaw, userPos);
      eventsService.track(
        'comensal.restaurante_visto',
        restaurantId: mapped.id,
        props: {
          'tiene_menu': mapped.todayMenu.isNotEmpty,
          'tiene_planes': mapped.hasPlan,
          'ofertas': mapped.offers.length,
        },
      );
      return mapped;
    } on ApiException catch (e) {
      if (e.status == 404 || e.code == 'RESTAURANTE_NO_ENCONTRADO') {
        return null;
      }
      rethrow;
    }
  }

  @override
  Future<List<MenuItem>> getTodayMenu(String restaurantId) async {
    final detail = await getRestaurantById(restaurantId);
    return detail?.todayMenu ?? const [];
  }

  static int _cartaCategoryRank(String categoria) =>
      switch (categoria.toUpperCase()) {
        'A_LA_CARTA' => 0,
        'BEBIDA' => 1,
        'EXTRA' => 2,
        _ => 3,
      };

  @override
  Future<List<PublicCartaItem>> getRestaurantCarta(String restaurantId) async {
    var slug = _slugById[restaurantId];
    if (slug == null || slug.isEmpty) {
      await getRestaurants();
      slug = _slugById[restaurantId] ?? restaurantId;
    }

    try {
      final raw = await guard(
        () => _api.send<dynamic>(
          'GET',
          '${ApiConfig.v1}/restaurantes/$slug/carta',
          auth: false,
        ),
      );
      final List<Map<String, dynamic>> rawItems;
      if (raw is List) {
        rawItems = _asListOfMaps(raw);
      } else if (raw is Map) {
        final map = _asMap(raw);
        if (map['items'] is List) {
          rawItems = _asListOfMaps(map['items']);
        } else if (map['carta'] is List) {
          rawItems = _asListOfMaps(map['carta']);
        } else if (map['platos'] is List) {
          rawItems = _asListOfMaps(map['platos']);
        } else {
          rawItems = const [];
        }
      } else {
        rawItems = const [];
      }

      final parsed = <PublicCartaItem>[];
      for (final item in rawItems) {
        final id = (item['id'] ?? '').toString();
        final name = (item['nombre'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        final seccion = (item['seccion'] ?? '').toString().toUpperCase();
        var categoria = (item['categoria'] ?? 'A_LA_CARTA')
            .toString()
            .toUpperCase();
        if (categoria == 'ALMUERZO' || categoria == 'EXTRA') {
          if (seccion == 'POSTRE') {
            categoria = 'POSTRE';
          } else if (seccion == 'JUGO' || seccion == 'BEBIDA') {
            categoria = 'BEBIDA';
          }
        }
        parsed.add(
          PublicCartaItem(
            id: id,
            name: name,
            category: categoria,
            priceCents: _asInt(item['precioCentavos']) ?? 0,
            order: _asInt(item['orden']) ?? 0,
            isSoldOut: item['agotado'] == true,
            description: (item['descripcion'] ?? '').toString().trim(),
            imageUrl: item['fotoUrl']?.toString(),
          ),
        );
      }
      parsed.sort((a, b) {
        final rankCmp = _cartaCategoryRank(a.category)
            .compareTo(_cartaCategoryRank(b.category));
        if (rankCmp != 0) return rankCmp;
        final ordCmp = a.order.compareTo(b.order);
        if (ordCmp != 0) return ordCmp;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return parsed;
    } on ApiException catch (e) {
      if (e.status == 404) return const [];
      rethrow;
    }
  }

  @override
  Future<List<PlanTemplate>> getPlanTemplates(String restaurantId) async {
    final detail = await getRestaurantById(restaurantId);
    if (detail == null) return const [];
    return _plansByRestaurantCache[detail.id] ?? const [];
  }

  @override
  Future<PlanTemplate?> getPlanTemplateById(String planId) async {
    final cached = _planCache[planId];
    if (cached != null) return cached;

    if (_restaurantCache.isEmpty) {
      await getRestaurants();
    }
    for (final id in _restaurantCache.keys.toList()) {
      await getRestaurantById(id);
      final found = _planCache[planId];
      if (found != null) return found;
    }
    return null;
  }

  @override
  Future<bool> requestPlan(String planId) async {
    final plan = await getPlanTemplateById(planId);
    if (plan == null) {
      throw ApiException(status: 404, code: 'ERROR_INTERNO');
    }
    var slug = _slugById[plan.restaurantId];
    if (slug == null || slug.isEmpty) {
      await getRestaurantById(plan.restaurantId);
      slug = _slugById[plan.restaurantId];
    }
    if (slug == null || slug.isEmpty) {
      throw ApiException(status: 404, code: 'RESTAURANTE_NO_ENCONTRADO');
    }

    if (_deferredCommit.isPending) {
      await _deferredCommit.flush();
    }

    final targetSlug = slug;
    final intent = 'solicitud-plan:$targetSlug:$planId';
    final key = _idempotency.keyFor(intent);
    await guard(
      () => _api.send<Map<String, dynamic>>(
        'POST',
        '${ApiConfig.v1}/restaurantes/$targetSlug/solicitudes-plan',
        body: {'planId': planId},
        idempotencyKey: key,
      ),
    );
    _idempotency.done(intent);
    eventsService.track(
      'comensal.plan_solicitado',
      restaurantId: plan.restaurantId,
      props: {'almuerzos': plan.lunches},
    );
    return true;
  }

  @override
  Future<bool> cancelPlanRequest(String planId) async {
    if (_pendingPlanId != planId) return false;
    _pendingPlanId = null;
    final cancelled = _deferredCommit.cancel();
    if (cancelled) {
      eventsService.track('comensal.plan_deshecho');
    }
    return cancelled;
  }

  // ---------------------------------------------------------------------------
  // C8 · Ciclo de vida de pedidos / preórdenes
  // ---------------------------------------------------------------------------

  @override
  Future<ActiveOrder?> getActiveOrder() async {
    final data = await guard(
      () =>
          _api.getMap('${ApiConfig.v1}/mis/pedidos', query: const {'limit': 5}),
    );
    final items = _asListOfMaps(data['items']);
    if (items.isEmpty) return null;

    final prefs = await SharedPreferences.getInstance();
    for (final item in items) {
      final estado = (item['estado'] ?? '').toString().toUpperCase();
      if (estado == 'EXPIRADA' ||
          estado == 'CANCELADA' ||
          estado == 'RECHAZADA' ||
          estado == 'FINALIZADA' ||
          estado == 'ENTREGADA' ||
          estado == 'ENTREGADO' ||
          estado == 'SERVIDA' ||
          estado == 'SERVIDO' ||
          estado == 'CANJEADA' ||
          estado == 'CANJEADO' ||
          estado == 'COMPLETADA' ||
          estado == 'COMPLETADO') {
        continue;
      }

      final id = (item['id'] ?? '').toString();
      final numero = (item['numero'] ?? '').toString();
      if (id.isNotEmpty && numero.isNotEmpty) {
        _orderIdByNumber[numero] = id;
      }

      // Corte diario estricto: toda preorden no cobrada en caja el día en que
      // se generó caduca al cambiar de día.
      final creado = DateTime.tryParse((item['creadoEn'] ?? '').toString());
      final hora = DateTime.tryParse(
        (item['horaLlegada'] ?? item['horaEstimada'] ?? '').toString(),
      );
      if ((creado != null && !_isTodayEcuador(creado)) ||
          (hora != null && !_isTodayEcuador(hora))) {
        if (id.isNotEmpty) unawaited(prefs.setBool('pedido_visto_$id', true));
        if (numero.isNotEmpty) {
          unawaited(prefs.setBool('pedido_visto_$numero', true));
        }
        continue;
      }

      final seenById =
          id.isNotEmpty && prefs.getBool('pedido_visto_$id') == true;
      final seenByNumber =
          numero.isNotEmpty && prefs.getBool('pedido_visto_$numero') == true;
      if (seenById || seenByNumber) continue;

      final mapped = _mapPedidoToActiveOrder(item);
      if (mapped.estaExpiradoLocalmente) continue;
      return mapped;
    }
    return null;
  }

  @override
  Future<ActiveOrder?> getLatestExpiredOrderToday() async {
    final data = await guard(
      () =>
          _api.getMap('${ApiConfig.v1}/mis/pedidos', query: const {'limit': 5}),
    );
    final items = _asListOfMaps(data['items']);
    if (items.isEmpty) return null;

    final prefs = await SharedPreferences.getInstance();
    for (final item in items) {
      final estado = (item['estado'] ?? '').toString().toUpperCase();
      if (estado == 'CANCELADA' ||
          estado == 'RECHAZADA' ||
          estado == 'FINALIZADA' ||
          estado == 'ENTREGADA' ||
          estado == 'ENTREGADO' ||
          estado == 'SERVIDA' ||
          estado == 'SERVIDO' ||
          estado == 'CANJEADA' ||
          estado == 'CANJEADO' ||
          estado == 'COMPLETADA' ||
          estado == 'COMPLETADO') {
        continue;
      }

      final id = (item['id'] ?? '').toString();
      final numero = (item['numero'] ?? '').toString();
      final creado = DateTime.tryParse((item['creadoEn'] ?? '').toString());
      final hora = DateTime.tryParse(
        (item['horaLlegada'] ?? item['horaEstimada'] ?? '').toString(),
      );
      if ((creado != null && !_isTodayEcuador(creado)) ||
          (hora != null && !_isTodayEcuador(hora))) {
        continue;
      }

      final seenById =
          id.isNotEmpty && prefs.getBool('pedido_visto_$id') == true;
      final seenByNumber =
          numero.isNotEmpty && prefs.getBool('pedido_visto_$numero') == true;
      if (seenById || seenByNumber) continue;

      final mapped = _mapPedidoToActiveOrder(item);
      if (mapped.estaExpiradoLocalmente) {
        return mapped;
      }
      // Hay una orden vigente más reciente del día: no mostrar expirada vieja.
      return null;
    }
    return null;
  }

  /// `HH:mm` de Ecuador → instante UTC ISO (`horaLlegada`); `null` si no aplica.
  /// Nunca supera las `23:59` del día actual de Ecuador.
  static String? _arrivalIso(String? hhmm) {
    if (hhmm == null || !RegExp(r'^\d{1,2}:\d{2}$').hasMatch(hhmm)) return null;
    final nowUtc = DateTime.now().toUtc();
    final endOfTodayUtc = EcuadorTime.todayAtUtc('23:59');
    var at = EcuadorTime.todayAtUtc(hhmm);
    if (!at.isAfter(nowUtc)) {
      at = nowUtc.add(const Duration(minutes: 15));
    } else if (at.difference(nowUtc) > const Duration(hours: 11)) {
      at = nowUtc.add(const Duration(hours: 11));
    }
    if (at.isAfter(endOfTodayUtc)) {
      at = endOfTodayUtc;
    }
    return at.toIso8601String();
  }

  /// Solo platos del menú publicado del día (p. ej. desayuno/plato suelto del día);
  /// los platos de la carta fija deben viajar en `cartaItems` (PR 7a / PR 9).
  static List<Map<String, dynamic>> _buildExtrasPayload({
    required List<String> platos,
    String? breakfastId,
  }) {
    return <Map<String, dynamic>>[
      if (platos.isEmpty && breakfastId != null && breakfastId.isNotEmpty)
        {'plato': breakfastId, 'cantidad': 1},
    ];
  }

  /// Ítems de carta fija (`A_LA_CARTA`, `EXTRA`, `BEBIDA`) en el formato
  /// oficial `cartaItems: [{ platoId, cantidad }]` (máx. 10 renglones en total).
  static List<Map<String, dynamic>> _buildCartaItemsPayload(
    List<({String platoId, int quantity})> cartaItems, {
    int existingExtrasCount = 0,
  }) {
    final maxAllowed = (10 - existingExtrasCount).clamp(0, 10);
    final payload = <Map<String, dynamic>>[];
    for (final c in cartaItems) {
      if (payload.length >= maxAllowed) break;
      if (c.platoId.isEmpty || c.quantity <= 0) continue;
      payload.add({'platoId': c.platoId, 'cantidad': c.quantity.clamp(1, 10)});
    }
    return payload;
  }

  OrderQuote? _parseCotizacion(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final rawLines = map['lineas'] is List ? map['lineas'] as List : const [];
    final lines = <OrderQuoteLine>[];
    for (final l in rawLines.whereType<Map>()) {
      final m = Map<String, dynamic>.from(l);
      lines.add(
        OrderQuoteLine(
          ref: (m['ref'] ?? '').toString(),
          tipo: (m['tipo'] ?? '').toString().toUpperCase(),
          nombre: (m['nombre'] ?? '').toString(),
          platoId: m['platoId']?.toString(),
          cantidad: _asInt(m['cantidad']) ?? 1,
          precioUnitarioCentavos: _asInt(m['precioUnitarioCentavos']) ?? 0,
          subtotalCentavos: _asInt(m['subtotalCentavos']) ?? 0,
          recargoCentavos: _asInt(m['recargoCentavos']) ?? 0,
          fuente: (m['fuente'] ?? 'CAJA').toString().toUpperCase(),
          cubiertoPorPlanCentavos: _asInt(m['cubiertoPorPlanCentavos']) ?? 0,
          porCobrarCentavos: _asInt(m['porCobrarCentavos']) ?? 0,
          omitida:
              (m['omitida'] == null ||
                  m['omitida'] == false ||
                  m['omitida'].toString().trim().isEmpty)
              ? null
              : m['omitida'].toString(),
        ),
      );
    }
    final rawAvisos = map['avisos'] is List ? map['avisos'] as List : const [];
    final avisos = <({String codigo, String? lineaRef})>[];
    for (final a in rawAvisos.whereType<Map>()) {
      avisos.add((
        codigo: (a['codigo'] ?? '').toString(),
        lineaRef: a['lineaRef']?.toString(),
      ));
    }
    return OrderQuote(
      estimada: map['estimada'] != false,
      subtotalCentavos: _asInt(map['subtotalCentavos']) ?? 0,
      recargoCentavos: _asInt(map['recargoCentavos']) ?? 0,
      totalCentavos: _asInt(map['totalCentavos']) ?? 0,
      cubiertoPorPlanCentavos: _asInt(map['cubiertoPorPlanCentavos']) ?? 0,
      saldoPorCobrarCentavos: _asInt(map['saldoPorCobrarCentavos']) ?? 0,
      lineas: lines,
      avisos: avisos,
      monedaCodigo: (map['monedaCodigo'] ?? 'USD').toString(),
    );
  }

  @override
  Future<OrderQuote?> quotePreorder({
    required String restaurantId,
    String? soupId,
    String? mainId,
    String? breakfastId,
    required bool takeaway,
    List<({String platoId, int quantity})> cartaItems = const [],
  }) async {
    final platos = <String>[
      if (soupId != null && soupId.isNotEmpty) soupId,
      if (mainId != null && mainId.isNotEmpty) mainId,
    ];
    final extras = _buildExtrasPayload(
      platos: platos,
      breakfastId: breakfastId,
    );
    final cartaPayload = _buildCartaItemsPayload(
      cartaItems,
      existingExtrasCount: extras.length,
    );
    if (platos.isEmpty && extras.isEmpty && cartaPayload.isEmpty) return null;

    final body = <String, dynamic>{
      'restaurante': restaurantId,
      'paraLlevar': takeaway,
      'almuerzo': platos.isNotEmpty ? {'platos': platos} : null,
      if (extras.isNotEmpty) 'extras': extras,
      if (cartaPayload.isNotEmpty) 'cartaItems': cartaPayload,
    };

    final res = await guard(
      () => _api.send<Map<String, dynamic>>(
        'POST',
        '${ApiConfig.v1}/mis/pedidos/cotizar',
        body: body,
      ),
    );
    return _parseCotizacion(res);
  }

  @override
  Future<ActiveOrder> preorder({
    required String restaurantId,
    String? soupId,
    String? mainId,
    String? breakfastId,
    String? offerId,
    required bool takeaway,
    String? estimatedArrival,
    List<({String platoId, int quantity})> cartaItems = const [],
  }) async {
    final platos = <String>[
      if (soupId != null && soupId.isNotEmpty) soupId,
      if (mainId != null && mainId.isNotEmpty) mainId,
    ];
    final extras = _buildExtrasPayload(
      platos: platos,
      breakfastId: breakfastId,
    );
    final cartaPayload = _buildCartaItemsPayload(
      cartaItems,
      existingExtrasCount: extras.length,
    );

    if (platos.isEmpty && extras.isEmpty && cartaPayload.isEmpty) {
      throw ApiException(
        status: 422,
        code: 'PEDIDO_VACIO',
        overrideMessage: offerId != null
            ? 'Las promociones se solicitan directamente en caja.'
            : null,
      );
    }

    final body = <String, dynamic>{
      'restaurante': restaurantId,
      'paraLlevar': takeaway,
      'horaLlegada': ?_arrivalIso(estimatedArrival),
      'almuerzo': platos.isNotEmpty ? {'platos': platos} : null,
      if (extras.isNotEmpty) 'extras': extras,
      if (cartaPayload.isNotEmpty) 'cartaItems': cartaPayload,
    };

    final extrasKey = extras
        .map((e) => '${e['plato']}x${e['cantidad']}')
        .join(',');
    final cartaKey = cartaPayload
        .map((e) => '${e['platoId']}x${e['cantidad']}')
        .join(',');
    final intent =
        'crear-pedido:$restaurantId:${platos.join(",")}:${breakfastId ?? ""}:$takeaway:$extrasKey:$cartaKey';
    final key = _idempotency.keyFor(intent);
    final res = await guard(
      () => _api.send<Map<String, dynamic>>(
        'POST',
        '${ApiConfig.v1}/mis/pedidos',
        body: body,
        idempotencyKey: key,
      ),
    );
    _idempotency.done(intent);
    final mapped = _mapPedidoToActiveOrder(res ?? const {});
    final eta =
        (estimatedArrival != null &&
            estimatedArrival.isNotEmpty &&
            estimatedArrival != 'En 15 min')
        ? estimatedArrival
        : (mapped.estimatedArrivalLabel ??
              _formatEcuadorTime(
                DateTime.now().toUtc().add(const Duration(minutes: 15)),
              ));
    if (mapped.orderNumber.isNotEmpty) {
      _estimatedArrivalByOrderNumber[mapped.orderNumber] = eta;
    }
    final order = ActiveOrder(
      id: mapped.id,
      restaurantId: mapped.restaurantId ?? restaurantId,
      orderNumber: mapped.orderNumber,
      status: mapped.status,
      rawEstado: mapped.rawEstado,
      restaurantName: mapped.restaurantName,
      qrPayload: mapped.qrPayload,
      detail: mapped.detail,
      soup: mapped.soup,
      main: mapped.main,
      takeaway: mapped.takeaway,
      takeawaySurcharge: mapped.takeawaySurcharge,
      singleLunchPrice: mapped.singleLunchPrice,
      basePriceCents: mapped.basePriceCents,
      takeawaySurchargeCents: mapped.takeawaySurchargeCents,
      totalCents: mapped.totalCents,
      estimatedArrivalLabel: eta,
      hasPlan: mapped.hasPlan,
      planCreditsUsed: mapped.planCreditsUsed,
      cashToCollectCents: mapped.cashToCollectCents,
      balancePaymentChannel: mapped.balancePaymentChannel,
      expiresAt: mapped.expiresAt,
      paidAmount: mapped.paidAmount,
      hasAlmuerzo: mapped.hasAlmuerzo,
      cartaItems: mapped.cartaItems,
      cotizacion: mapped.cotizacion,
    );
    eventsService.track(
      'comensal.preorden_creada',
      restaurantId: restaurantId,
      props: {'para_llevar': takeaway, 'por_plan': order.usaPlan},
    );
    return order;
  }

  @override
  Future<bool> cancelPreorder(String orderNumber) async {
    var uuid = _orderIdByNumber[orderNumber];
    if (uuid == null || uuid.isEmpty) {
      await getActiveOrder();
      uuid = _orderIdByNumber[orderNumber];
    }
    if (uuid == null || uuid.isEmpty) return false;

    await guard(
      () => _api.send<Map<String, dynamic>>(
        'POST',
        '${ApiConfig.v1}/mis/pedidos/$uuid/cancelar',
      ),
    );
    eventsService.track('comensal.preorden_cancelada');
    return true;
  }

  @override
  Future<bool> acknowledgeOrder(String orderNumber) async {
    final prefs = await SharedPreferences.getInstance();
    final uuid = _orderIdByNumber[orderNumber];
    if (uuid != null && uuid.isNotEmpty) {
      await prefs.setBool('pedido_visto_$uuid', true);
    }
    if (orderNumber.isNotEmpty) {
      await prefs.setBool('pedido_visto_$orderNumber', true);
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  // C6 · Perfil
  // ---------------------------------------------------------------------------

  @override
  Future<CustomerProfile> getProfile() async {
    MeInfo me;
    try {
      final meMap = await guard(() => _api.getMap('${ApiConfig.v1}/auth/me'));
      me = MeInfo.fromJson(meMap);
    } catch (_) {
      me = MeInfo(
        userId: _session?.userId ?? '',
        name: _session?.userName ?? 'Comensal',
        restaurants: _session?.restaurants ?? const [],
      );
    }

    String? habitualPlanName;
    String? habitualRestId;
    List<String> habitualIncludes = const [];

    try {
      final pase = await guard(() => _api.getMap('${ApiConfig.v1}/pase'));
      final locales = _asListOfMaps(pase['locales']);
      for (final local in locales) {
        final planes = _asListOfMaps(local['planes']);
        if (planes.isEmpty) continue;
        final rest = _asMap(local['restaurante']);
        habitualRestId = (rest['id'] ?? '').toString();
        final slug = (rest['slug'] ?? '').toString();
        if (habitualRestId.isNotEmpty && slug.isNotEmpty) {
          _slugById[habitualRestId] = slug;
        }
        habitualPlanName = (planes.first['nombre'] ?? '').toString();
        break;
      }
    } catch (_) {
      // Si no tiene pase activo o falla, se conserva perfil básico.
    }

    if (habitualRestId != null &&
        habitualRestId.isNotEmpty &&
        !_plansByRestaurantCache.containsKey(habitualRestId)) {
      try {
        await getRestaurantById(habitualRestId);
      } catch (_) {}
    }

    if (habitualPlanName != null && habitualPlanName.isNotEmpty) {
      habitualIncludes = _planIncludesByName[habitualPlanName] ?? const [];
    }

    final storedPhone = await _profileStore.getPhone();
    final formattedPhone = storedPhone != null && storedPhone.trim().isNotEmpty
        ? Phone.toLocal(storedPhone)
        : '';

    return CustomerProfile(
      name: me.name.isNotEmpty ? me.name : (_session?.userName ?? 'Comensal'),
      phone: formattedPhone.isEmpty
          ? 'Sin teléfono registrado'
          : formattedPhone,
      habitualPlanName:
          (habitualPlanName != null && habitualPlanName.isNotEmpty)
          ? habitualPlanName
          : null,
      habitualPlanIncludes: habitualIncludes,
      supportWhatsApp: SupportConfig.whatsApp,
    );
  }

  // ---------------------------------------------------------------------------
  // C10 · Opiniones ("¿Qué tal hoy?")
  // ---------------------------------------------------------------------------

  @override
  Future<PendingFeedback?> getPendingFeedback() async {
    final list = _asListOfMaps(
      await guard(
        () => _api.getList('${ApiConfig.v1}/mis/opiniones/pendientes'),
      ),
    );
    if (list.isEmpty) return null;
    final first = list.first;
    final consumo = _asMap(first['consumo']);
    final rest = _asMap(consumo['restaurante']);
    final id = (consumo['id'] ?? '').toString();
    if (id.isEmpty) return null;

    return PendingFeedback(
      redemptionId: id,
      restaurantId: (rest['id'] ?? '').toString(),
      restaurantName: (rest['nombre'] ?? '').toString(),
      validatedAt:
          DateTime.tryParse((consumo['fecha'] ?? '').toString()) ??
          DateTime.now(),
    );
  }

  @override
  Future<bool> submitFeedback(
    String redemptionId, {
    required String tag,
    String? note,
  }) async {
    const tagMap = <String, String>{
      'Rico': 'RICO',
      'Rápido': 'RAPIDO',
      'Porción': 'BUENA_PORCION',
    };
    final apiTag = tagMap[tag] ?? tag.toUpperCase().replaceAll(' ', '_');
    final intent = 'opinion:$redemptionId';
    final key = _idempotency.keyFor(intent);
    try {
      await guard(
        () => _api.send<dynamic>(
          'POST',
          '${ApiConfig.v1}/mis/consumos/$redemptionId/opinion',
          body: {
            'etiquetas': [apiTag],
            if (note != null && note.trim().isNotEmpty)
              'comentario': note.trim(),
          },
          idempotencyKey: key,
        ),
      );
      _idempotency.done(intent);
      eventsService.track(
        'comensal.opinion_enviada',
        props: {
          'etiqueta': apiTag,
          'con_nota': note != null && note.trim().isNotEmpty,
        },
      );
      return true;
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 409) {
        _idempotency.done(intent);
      }
      rethrow;
    }
  }

  @override
  Future<bool> dismissFeedback(String redemptionId) async {
    final intent = 'opinion-descartar:$redemptionId';
    final key = _idempotency.keyFor(intent);
    try {
      await guard(
        () => _api.send<dynamic>(
          'POST',
          '${ApiConfig.v1}/mis/consumos/$redemptionId/opinion/descartar',
          idempotencyKey: key,
        ),
      );
      _idempotency.done(intent);
      eventsService.track('comensal.opinion_descartada');
      return true;
    } on ApiException catch (e) {
      if (e.status == 404 ||
          e.status == 409 ||
          e.code == 'OPINION_YA_ENVIADA' ||
          e.code == 'OPINION_VENCIDA' ||
          e.code == 'CONSUMO_REVERTIDO') {
        _idempotency.done(intent);
        return true;
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // C7 / C9 · Mesas compartidas (Fase 5)
  // ---------------------------------------------------------------------------

  @override
  Future<SharedTable> openSharedTable({
    required String restaurantId,
    required String time,
    int partySize = 2,
    bool takeaway = false,
    TableMode mode = TableMode.eachOwn,
  }) async {
    final normalizedPartySize = partySize < 2 ? 2 : partySize;
    final nowUtc = DateTime.now().toUtc();
    final endOfTodayUtc = EcuadorTime.todayAtUtc('23:59');
    var arrivalUtc = EcuadorTime.todayAtUtc(time);
    if (!arrivalUtc.isAfter(nowUtc)) {
      arrivalUtc = nowUtc.add(const Duration(minutes: 15));
    } else if (arrivalUtc.difference(nowUtc) > const Duration(hours: 11)) {
      arrivalUtc = nowUtc.add(const Duration(hours: 11));
    }
    if (arrivalUtc.isAfter(endOfTodayUtc)) {
      arrivalUtc = endOfTodayUtc;
    }

    final apiMode = mode == TableMode.hostPays ? 'INVITO_YO' : 'CADA_UNO';
    final intent =
        'mesa-open:$restaurantId:$time:$apiMode:$takeaway:$normalizedPartySize';
    final key = _idempotency.keyFor(intent);
    try {
      final res = await guard(
        () => _api.send<Map<String, dynamic>>(
          'POST',
          '${ApiConfig.v1}/mis/mesas',
          body: {
            'restaurante': restaurantId,
            'horaLlegada': arrivalUtc.toIso8601String(),
            'modo': apiMode,
            'paraLlevar': takeaway,
          },
          idempotencyKey: key,
        ),
      );
      _idempotency.done(intent);
      final rawId = (res?['id'] ?? '').toString();
      if (rawId.isNotEmpty) {
        _tablePrefsById[rawId] = (
          partySize: normalizedPartySize,
          takeaway: takeaway,
        );
      }
      final table = await _mapMesaResponseToSharedTable(
        res ?? const {},
        overridePartySize: normalizedPartySize,
        overrideTakeaway: takeaway,
      );
      eventsService.track(
        'comensal.mesa_abierta',
        restaurantId: restaurantId,
        props: {
          'hora': table.time,
          'personas': table.effectivePartySize,
          'para_llevar': table.takeaway,
        },
      );
      return table;
    } on ApiException catch (e) {
      if (e.status == 400 || e.status == 404 || e.status == 409) {
        _idempotency.done(intent);
      }
      rethrow;
    }
  }

  @override
  Future<SharedTable?> getSharedTable(String tableId) async {
    final cleanId = tableId.trim();
    if (cleanId.isEmpty) return null;

    // 1. Consulta primero la invitación pública (`auth: false`) para evitar un 401
    // innecesario si el invitado abrió el enlace con el token vencido o en frío.
    try {
      final inv = await guard(
        () => _api.getMap(
          '${ApiConfig.v1}/mesas/invitacion/$cleanId',
          auth: false,
        ),
      );
      final estado = (inv['estado'] ?? '').toString().toUpperCase();
      final motivo = (inv['motivo'] ?? '').toString().toUpperCase();
      if (estado == 'FINALIZADA' ||
          estado == 'CANCELADA' ||
          estado == 'EXPIRADA' ||
          motivo == 'MESA_CERRADA' ||
          motivo == 'MESA_VENCIDA') {
        return null;
      }
      if (motivo == 'YA_ERES_MIEMBRO' && (_session?.isAuthenticated ?? false)) {
        try {
          final mine = await guard(
            () => _api.getMap('${ApiConfig.v1}/mis/mesas/$cleanId'),
          );
          return await _mapMesaResponseToSharedTable(mine);
        } on ApiException {
          // Si falló la vista privada, continúa con el detalle de invitación.
        }
      }
      return await _mapInvitacionToSharedTable(inv);
    } on ApiException catch (e) {
      if (e.isNetwork) rethrow;
      if (e.status == 404 || e.code == 'MESA_NO_ENCONTRADA') {
        // Puede ser un ID privado donde el usuario ya es miembro.
      }
    }

    // 2. Respaldo: vista privada para miembros ya autenticados.
    if (!(_session?.isAuthenticated ?? false)) return null;
    try {
      final res = await guard(
        () => _api.getMap('${ApiConfig.v1}/mis/mesas/$cleanId'),
      );
      final estado = (res['estado'] ?? '').toString().toUpperCase();
      if (estado == 'FINALIZADA' ||
          estado == 'CANCELADA' ||
          estado == 'EXPIRADA') {
        return null;
      }
      final hora = DateTime.tryParse((res['horaLlegada'] ?? '').toString());
      final creado = DateTime.tryParse((res['creadoEn'] ?? '').toString());
      if ((hora != null && !_isTodayEcuador(hora)) ||
          (creado != null && !_isTodayEcuador(creado))) {
        unawaited(cancelSharedTable(cleanId).catchError((_) {}));
        return null;
      }
      return await _mapMesaResponseToSharedTable(res);
    } on ApiException catch (e) {
      if (e.status == 404 ||
          e.status == 403 ||
          e.code == 'MESA_NO_ENCONTRADA') {
        return null;
      }
      rethrow;
    }
  }

  @override
  Future<SharedTable> setTableMode(String tableId, TableMode mode) async {
    // TODO(backend): B-12a — No existe PATCH /v1/mis/mesas/{id} para cambiar el modo tras crear la mesa.
    throw ApiException(
      status: 501,
      code: 'MODO_MESA_NO_EDITABLE',
      overrideMessage: 'Cambiar quién paga después de abrir la mesa no está disponible todavía.',
    );
  }

  @override
  Future<SharedTable> notifyKitchen(String tableId) async {
    // TODO(backend): B-12b — No existe endpoint para marcar "en camino" / "avisar a cocina" post-creación.
    throw ApiException(
      status: 501,
      code: 'AVISAR_COCINA_NO_DISPONIBLE',
      overrideMessage: 'Avisar a cocina aún no está disponible.',
    );
  }

  @override
  Future<SharedTable> joinTable(
    String tableId, {
    required String name,
    required String soup,
    required String main,
    required bool takeaway,
  }) async {
    // TODO(backend): B-12c — POST /v1/mesas/invitacion/{id}/unirse solo acepta { paraLlevar } (sin selección de platos ni nombre libre).
    final intent = 'mesa-join:$tableId:$takeaway';
    final key = _idempotency.keyFor(intent);
    try {
      final res = await guard(
        () => _api.send<Map<String, dynamic>>(
          'POST',
          '${ApiConfig.v1}/mesas/invitacion/$tableId/unirse',
          body: {'paraLlevar': takeaway},
          idempotencyKey: key,
        ),
      );
      _idempotency.done(intent);
      final table = await _mapMesaResponseToSharedTable(res ?? const {});
      eventsService.track(
        'comensal.mesa_unida',
        restaurantId: table.restaurantId,
        props: {'para_llevar': takeaway, 'miembros': table.members.length},
      );
      return table;
    } on ApiException catch (e) {
      if (e.status == 400 || e.status == 404 || e.status == 409) {
        _idempotency.done(intent);
      }
      rethrow;
    }
  }

  @override
  Future<SharedTable> updateTableSelection(
    String tableId, {
    required List<String> lunchDishIds,
    List<({String dishId, int quantity})> extras = const [],
  }) async {
    final cleanLunchIds = lunchDishIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toList();
    final extrasBody = [
      for (final e in extras)
        if (e.dishId.trim().isNotEmpty && e.quantity > 0)
          {'platoId': e.dishId.trim(), 'cantidad': e.quantity},
    ];
    final res = await guard(
      () => _api.send<Map<String, dynamic>>(
        'PUT',
        '${ApiConfig.v1}/mis/mesas/$tableId/seleccion',
        body: {
          'almuerzo': {'platos': cleanLunchIds},
          'extras': extrasBody,
        },
      ),
    );
    if (res != null && (res['id'] ?? '').toString().isNotEmpty) {
      return _mapMesaResponseToSharedTable(res);
    }
    final refreshed = await getSharedTable(tableId);
    if (refreshed != null) return refreshed;
    throw ApiException(status: 404, code: 'MESA_NO_ENCONTRADA');
  }

  /// Cancela una mesa compartida abierta (solo anfitrión, antes de validar en caja).
  @override
  Future<void> cancelSharedTable(String tableId) async {
    await guard(
      () => _api.send<Map<String, dynamic>>(
        'POST',
        '${ApiConfig.v1}/mis/mesas/$tableId/cancelar',
      ),
    );
    _tablePrefsById.remove(tableId);
    eventsService.track('comensal.mesa_cancelada');
  }

  Future<SharedTable> _mapMesaResponseToSharedTable(
    Map<String, dynamic> json, {
    int? overridePartySize,
    bool? overrideTakeaway,
  }) async {
    final id = (json['id'] ?? '').toString();
    final invitacion = (json['invitacion'] ?? id).toString();
    final rest = _asMap(json['restaurante']);
    final restId = (rest['id'] ?? '').toString();
    final restSlug = (rest['slug'] ?? '').toString();
    if (restId.isNotEmpty && restSlug.isNotEmpty) {
      _slugById[restId] = restSlug;
    }
    final cachedRest = await _resolveRestaurantForTable(restId, restSlug);

    final anfitrion = _asMap(json['anfitrion']);
    final hostName = (anfitrion['nombre'] ?? '').toString();
    final hora = DateTime.tryParse((json['horaLlegada'] ?? '').toString());
    final modoRaw = (json['modo'] ?? 'CADA_UNO').toString().toUpperCase();
    final estado = (json['estado'] ?? 'ABIERTA').toString().toUpperCase();
    final cot = _parseCotizacion(json['cotizacion']);
    if (cot != null && id.isNotEmpty) {
      _tableTotalCentsById[id] = cot.saldoPorCobrarCentavos;
    } else if (id.isNotEmpty && json['totalCentavos'] != null) {
      final rawTotal = _asInt(json['totalCentavos']);
      if (rawTotal != null) _tableTotalCentsById[id] = rawTotal;
    }

    final members = <TableMember>[];
    for (final raw in _asListOfMaps(json['miembros'])) {
      final nombre = (raw['nombre'] ?? '').toString();
      final selection = _parseMemberSelection(raw['seleccion']);
      members.add(
        TableMember(
          id: raw['soyYo'] == true ? 'self' : nombre,
          name: nombre,
          isHost: raw['esAnfitrion'] == true,
          takeaway: raw['paraLlevar'] == true,
          soup: selection?.soup,
          main: selection?.main,
          selection: selection,
        ),
      );
    }

    final savedPrefs = _tablePrefsById[id];
    final inferredParty =
        _asInt(json['personas']) ??
        overridePartySize ??
        savedPrefs?.partySize ??
        members.length;
    final partySize = inferredParty < 2 ? 2 : inferredParty;
    final takeaway =
        overrideTakeaway ??
        (json['paraLlevar'] == true) ||
            members.any((m) => m.takeaway) ||
            (savedPrefs?.takeaway ?? false);

    return _buildSharedTable(
      id: id,
      invitacion: invitacion,
      restaurantId: restId,
      restaurantName: (rest['nombre'] ?? cachedRest?.name ?? '').toString(),
      hostName: hostName,
      time: _formatEcuadorTime(hora),
      mode: modoRaw == 'INVITO_YO' ? TableMode.hostPays : TableMode.eachOwn,
      members: members,
      onTheWay:
          estado == 'EN_CAMINO' ||
          estado == 'EN_MESA' ||
          estado == 'EN_PREPARACION',
      status: estado,
      scheduledAt: hora?.toUtc(),
      partySize: partySize,
      takeaway: takeaway,
      restaurant: cachedRest,
    );
  }

  /// Parsea `miembros[].seleccion` respetando estrictamente `null` (nunca infiere platos ajenos).
  TableMemberSelection? _parseMemberSelection(Object? raw) {
    if (raw == null || raw is! Map) return null;
    final map = _asMap(raw);
    String? soup;
    String? main;
    final lunchIds = <String>[];
    final lunchNames = <String>[];

    void consumeLunchList(List list) {
      for (final entry in list) {
        if (entry is Map) {
          final p = _asMap(entry);
          final id = (p['id'] ?? p['platoId'] ?? '').toString().trim();
          final name = (p['nombre'] ?? '').toString().trim();
          final sec = (p['seccion'] ?? '').toString().toUpperCase();
          if (id.isNotEmpty) lunchIds.add(id);
          if (name.isNotEmpty) {
            lunchNames.add(name);
            if (sec == 'SOPA') {
              soup ??= name;
            } else if (sec == 'FUERTE' ||
                sec == 'SEGUNDO' ||
                sec == 'PLATO_FUERTE') {
              main ??= name;
            } else {
              if (main != null) {
                soup ??= name;
              }
              main ??= name;
            }
          }
        } else if (entry is String && entry.trim().isNotEmpty) {
          final val = entry.trim();
          lunchIds.add(val);
        }
      }
    }

    final almuerzo = map['almuerzo'];
    if (almuerzo is Map) {
      final aMap = _asMap(almuerzo);
      if (aMap['platos'] is List) {
        consumeLunchList(aMap['platos'] as List);
      }
      final sRaw = aMap['sopa']?.toString().trim();
      final mRaw = (aMap['segundo'] ?? aMap['fuerte'])?.toString().trim();
      if (sRaw != null && sRaw.isNotEmpty) soup ??= sRaw;
      if (mRaw != null && mRaw.isNotEmpty) main ??= mRaw;
    } else if (almuerzo is List) {
      consumeLunchList(almuerzo);
    }

    final extras = <TableSelectionExtra>[];
    if (map['extras'] is List) {
      for (final entry in map['extras'] as List) {
        if (entry is Map) {
          final ex = _asMap(entry);
          final platoMap = ex['plato'] is Map
              ? _asMap(ex['plato'])
              : const <String, dynamic>{};
          final dishId = (ex['platoId'] ?? platoMap['id'] ?? ex['id'] ?? '')
              .toString()
              .trim();
          final name = (ex['nombre'] ?? platoMap['nombre'] ?? '')
              .toString()
              .trim();
          final qty = _asInt(ex['cantidad']) ?? 1;
          if (name.isNotEmpty || dishId.isNotEmpty) {
            extras.add(
              TableSelectionExtra(
                dishId: dishId,
                name: name.isNotEmpty ? name : dishId,
                quantity: qty < 1 ? 1 : qty,
              ),
            );
          }
        } else if (entry is String && entry.trim().isNotEmpty) {
          extras.add(
            TableSelectionExtra(
              dishId: entry.trim(),
              name: entry.trim(),
              quantity: 1,
            ),
          );
        }
      }
    }

    return TableMemberSelection(
      lunchDishes: lunchNames.isNotEmpty ? lunchNames : lunchIds,
      soup: soup,
      main: main,
      extras: extras,
    );
  }

  Future<SharedTable> _mapInvitacionToSharedTable(
    Map<String, dynamic> json,
  ) async {
    final id = (json['id'] ?? '').toString();
    final rest = _asMap(json['restaurante']);
    final restId = (rest['id'] ?? '').toString();
    final restSlug = (rest['slug'] ?? '').toString();
    if (restId.isNotEmpty && restSlug.isNotEmpty) {
      _slugById[restId] = restSlug;
    }
    final cachedRest = await _resolveRestaurantForTable(restId, restSlug);

    final anfitrion = _asMap(json['anfitrion']);
    final hostName = (anfitrion['nombre'] ?? '').toString();
    final hora = DateTime.tryParse((json['horaLlegada'] ?? '').toString());
    final modoRaw = (json['modo'] ?? 'CADA_UNO').toString().toUpperCase();
    final estado = (json['estado'] ?? 'ABIERTA').toString().toUpperCase();
    final cot = _parseCotizacion(json['cotizacion']);
    if (cot != null && id.isNotEmpty) {
      _tableTotalCentsById[id] = cot.saldoPorCobrarCentavos;
    } else if (id.isNotEmpty && json['totalCentavos'] != null) {
      final rawTotal = _asInt(json['totalCentavos']);
      if (rawTotal != null) _tableTotalCentsById[id] = rawTotal;
    }
    final count = (_asInt(json['personas']) ?? 1).clamp(1, 50);

    final members = <TableMember>[
      TableMember(id: 'host', name: hostName, isHost: true),
      for (var i = 1; i < count; i++)
        TableMember(id: 'guest-$i', name: 'Acompañante $i', isHost: false),
    ];

    final savedPrefs = _tablePrefsById[id];
    final partySize = count > 2 ? count : (savedPrefs?.partySize ?? 2);
    final takeaway =
        (json['paraLlevar'] == true) || (savedPrefs?.takeaway ?? false);

    return _buildSharedTable(
      id: id,
      invitacion: id,
      restaurantId: restId,
      restaurantName: (rest['nombre'] ?? cachedRest?.name ?? '').toString(),
      hostName: hostName,
      time: _formatEcuadorTime(hora),
      mode: modoRaw == 'INVITO_YO' ? TableMode.hostPays : TableMode.eachOwn,
      members: members,
      onTheWay:
          estado == 'EN_CAMINO' ||
          estado == 'EN_MESA' ||
          estado == 'EN_PREPARACION',
      status: estado,
      scheduledAt: hora?.toUtc(),
      partySize: partySize,
      takeaway: takeaway,
      restaurant: cachedRest,
    );
  }

  SharedTable _buildSharedTable({
    required String id,
    required String invitacion,
    required String restaurantId,
    required String restaurantName,
    required String hostName,
    required String time,
    required TableMode mode,
    required List<TableMember> members,
    required bool onTheWay,
    required String status,
    DateTime? scheduledAt,
    required int partySize,
    required bool takeaway,
    Restaurant? restaurant,
  }) {
    final soups =
        restaurant?.todayMenu
            .where((m) => m.category == 'Sopa' && !m.isSoldOut)
            .map((m) => m.name)
            .toList() ??
        const <String>[];
    final mains =
        restaurant?.todayMenu
            .where((m) => m.category == 'Plato Fuerte' && !m.isSoldOut)
            .map(
              (m) => TableDish(
                id: m.id,
                name: m.name,
                price: m.price ?? restaurant.singleLunchPrice,
                imageUrl: m.imageUrl,
                isVeggie: m.isVeggie,
              ),
            )
            .toList() ??
        const <TableDish>[];

    return SharedTable(
      id: id,
      restaurantId: restaurantId,
      restaurantName: restaurantName,
      hostName: hostName,
      time: time,
      qrPayload: 'BCD-MESA-$id',
      shareUrl: 'bocadoo://mesa/$invitacion',
      mode: mode,
      members: members,
      onTheWay: onTheWay,
      status: status,
      scheduledAt: scheduledAt,
      partySize: partySize < 2 ? 2 : partySize,
      takeaway: takeaway,
      occupancyLabel: _mapOccupancyLabel(restaurant?.occupancy),
      soups: soups,
      mains: mains,
      takeawaySurcharge: restaurant?.takeawaySurcharge ?? 0.25,
    );
  }

  Future<Restaurant?> _resolveRestaurantForTable(
    String restaurantId,
    String slug,
  ) async {
    final cached = _restaurantCache[restaurantId];
    if (cached != null && cached.todayMenu.isNotEmpty) return cached;
    final resolvedSlug = slug.isNotEmpty
        ? slug
        : (_slugById[restaurantId] ?? '');
    if (resolvedSlug.isEmpty) return cached;
    try {
      final results = await Future.wait([
        guard(
          () => _api.getMap(
            '${ApiConfig.v1}/restaurantes/$resolvedSlug',
            auth: false,
          ),
        ),
        _fetchOffersSafe(resolvedSlug),
      ]);
      final detail = results[0] as Map<String, dynamic>;
      final offersRaw = results[1] as List<Map<String, dynamic>>;
      return _mapDetailToRestaurant(detail, offersRaw, null);
    } catch (_) {
      return cached;
    }
  }

  String _mapOccupancyLabel(String? occupancy) => switch (occupancy) {
    'LLENO' => 'Lleno',
    'MOVIDO' => 'Con gente',
    _ => 'Tranquilo',
  };

  // ---------------------------------------------------------------------------
  // Mapeos internos y helpers
  // ---------------------------------------------------------------------------

  Future<List<Map<String, dynamic>>> _fetchOffersSafe(String slug) async {
    try {
      final res = await guard(
        () => _api.getMap(
          '${ApiConfig.v1}/restaurantes/$slug/ofertas',
          auth: false,
        ),
      );
      return _asListOfMaps(res['items']);
    } catch (_) {
      return const [];
    }
  }

  Future<LatLng?> _resolveUserPosition() async {
    if (_positionResolved && _cachedUserPosition != null) {
      return _cachedUserPosition;
    }
    _positionResolved = true;

    final savedLat = await _profileStore.getLat();
    final savedLng = await _profileStore.getLng();
    if (LocationService.isValidCoordinate(savedLat, savedLng)) {
      final saved = LatLng(savedLat!, savedLng!);
      if (LocationService.meters(saved, LocationService.fallbackPuce) <=
          1000000) {
        _cachedUserPosition = saved;
        return _cachedUserPosition;
      }
    }

    final (_, current) = await LocationService.resolveWithFallback();
    _cachedUserPosition = current;
    return _cachedUserPosition;
  }

  Restaurant _mapCardToRestaurant(Map<String, dynamic> json, LatLng? userPos) {
    final id = (json['id'] ?? '').toString();
    final slug = (json['slug'] ?? '').toString();
    if (id.isNotEmpty && slug.isNotEmpty) {
      _slugById[id] = slug;
    }

    final prev = _restaurantCache[id];
    final rawLat = _asDouble(json['latitud']);
    final rawLng = _asDouble(json['longitud']);
    final validRestCoords = LocationService.isValidCoordinate(rawLat, rawLng);
    final lat = validRestCoords ? rawLat : null;
    final lng = validRestCoords ? rawLng : null;
    final distanceMeters = _computeDistanceMeters(userPos, lat, lng);
    final distanceKm = distanceMeters != null
        ? (distanceMeters / 100.0).round() / 10.0
        : 99.0;

    final tags = _asStringList(json['etiquetas']);
    final categories = <String>{
      'Todos',
      for (final t in tags) _capitalizeTag(t),
    }.toList();
    final zona = _asMap(json['zona']);
    final logoUrl = json['logoUrl']?.toString();
    final desc = (json['descripcionCorta'] ?? '').toString().trim();
    final ocupacion = json['ocupacion'] is Map
        ? _asMap(json['ocupacion'])
        : const <String, dynamic>{};
    final nivelRaw = ocupacion['nivel']?.toString().toUpperCase();
    final estadoRaw = (json['estado'] ?? 'ACTIVO').toString().toUpperCase();
    final isPausedFromServer = estadoRaw == 'PAUSADO' || estadoRaw == 'CERRADO';
    final isOpenFromServer = !isPausedFromServer && nivelRaw != 'CERRADO';
    final openNow = json['abiertoAhora'] is bool
        ? json['abiertoAhora'] as bool
        : isOpenFromServer;
    final menuSoldOut = json['menuAgotado'] == true;
    final mappedOccupancy = !isOpenFromServer
        ? 'CERRADO'
        : (ocupacion['lleno'] == true ? 'LLENO' : _mapOccupancy(nivelRaw));
    final fullRaw =
        ocupacion['llenoHasta'] ??
        ocupacion['hasta'] ??
        json['llenoManualHasta'];
    final fullUntil = fullRaw is String && fullRaw.isNotEmpty
        ? DateTime.tryParse(fullRaw)?.toLocal()
        : null;
    final singlePrice = Money.fromCents(
      _asInt(json['precioSueltoCentavos']) ?? 300,
    );
    final rawRecargo = _asInt(json['recargoParaLlevarCentavos']);
    final seats = _asInt(json['puestos']) ?? prev?.seats;
    final cardMenuHoy = json['menuHoy'] is Map
        ? _asMap(json['menuHoy'])
        : const <String, dynamic>{};
    final cardMenuItems = _parseMenuItemsFromMenuHoy(cardMenuHoy, json);
    final effectiveTodayMenu = cardMenuItems.isNotEmpty
        ? cardMenuItems
        : (prev?.todayMenu ?? const <MenuItem>[]);

    final rawOpen = json['horaApertura']?.toString().trim();
    final rawClose = json['horaCierre']?.toString().trim();
    final serverSchedule = (rawOpen != null &&
            rawOpen.isNotEmpty &&
            rawClose != null &&
            rawClose.isNotEmpty)
        ? '$rawOpen - $rawClose'
        : (json['horarios'] is List && (json['horarios'] as List).isNotEmpty
              ? _formatTodaySchedule(_asListOfMaps(json['horarios']))
              : (prev?.schedule ?? RestaurantScheduleHours.defaults.scheduleLabel));
    final resolvedSchedule = RestaurantScheduleStore.instance
        .resolveHours(id, fallbackSchedule: serverSchedule)
        .scheduleLabel;

    final mapped = Restaurant(
      id: id,
      slug: slug.isEmpty ? prev?.slug : slug,
      name: (json['nombre'] ?? '').toString(),
      description: desc,
      address: (json['direccion'] ?? '').toString(),
      zone: (zona['nombre'] ?? '').toString(),
      distanceKm: distanceKm,
      distanceMeters: distanceMeters,
      imageUrl: logoUrl ?? '',
      logoUrl: logoUrl,
      singleLunchPrice: singlePrice,
      planLunchPrice: prev?.planLunchPrice,
      occupancy: mappedOccupancy,
      isOpen: isOpenFromServer,
      status: estadoRaw,
      openNow: openNow,
      menuSoldOut: menuSoldOut,
      categories: categories,
      todayMenu: effectiveTodayMenu,
      featuredDish: (prev != null && prev.featuredDish.isNotEmpty)
          ? prev.featuredDish
          : (desc.isNotEmpty ? desc : 'Menú del día'),
      hasPlan: prev?.hasPlan ?? false,
      offers: prev?.offers ?? const [],
      schedule: resolvedSchedule,
      tags: tags,
      juice: prev?.juice ?? '',
      dessert: prev?.dessert ?? '',
      takeawaySurcharge: rawRecargo != null
          ? Money.fromCents(rawRecargo)
          : (prev?.takeawaySurcharge ?? 0.25),
      latitude: lat,
      longitude: lng,
      fullUntil: fullUntil,
      seats: seats,
    );

    final isPublished = _isMenuPublishedJson(
      json,
      cardMenuHoy,
      effectiveTodayMenu,
    );
    if (menuSoldOut) {
      _todayMenuAvailabilityByRest[id] = MenuAvailabilityState.agotadoTotal;
      _todayMenuPublishedByRest[id] = false;
    } else if (isPublished) {
      final avail = effectiveTodayMenu.isNotEmpty
          ? mapped.menuAvailabilityState
          : MenuAvailabilityState.disponible;
      _todayMenuAvailabilityByRest[id] = avail;
      _todayMenuPublishedByRest[id] = avail == MenuAvailabilityState.disponible;
    } else if (json['menuHoyPublicado'] == false ||
        json['menuPublicado'] == false ||
        json['tieneMenuHoy'] == false) {
      _todayMenuAvailabilityByRest[id] = MenuAvailabilityState.sinPublicar;
      _todayMenuPublishedByRest[id] = false;
    }
    _restaurantCache[id] = mapped;
    return mapped;
  }

  /// Evalúa de forma flexible si el menú del día está publicado usando
  /// cualquiera de los indicadores reales devueltos por el backend.
  bool _isMenuPublishedJson(
    Map<String, dynamic> json,
    Map<String, dynamic> menuHoy,
    List<MenuItem> parsedItems,
  ) {
    if (parsedItems.isNotEmpty) return true;
    if (json['menuPublicado'] == true ||
        json['menuHoyPublicado'] == true ||
        json['tieneMenuHoy'] == true ||
        menuHoy['publicado'] == true ||
        menuHoy['menuPublicado'] == true ||
        menuHoy['tieneMenuHoy'] == true) {
      return true;
    }
    final estadoMenu =
        (json['estadoMenu'] ?? menuHoy['estadoMenu'] ?? menuHoy['estado'] ?? '')
            .toString()
            .trim()
            .toUpperCase();
    if (estadoMenu == 'PUBLICADO') return true;
    final rawPlatos = menuHoy['platos'] ?? json['platos'];
    if (rawPlatos is List && rawPlatos.isNotEmpty) return true;
    for (final sec in _asListOfMaps(menuHoy['secciones'])) {
      if (_asListOfMaps(sec['platos']).isNotEmpty) return true;
    }
    return false;
  }

  List<MenuItem> _parseMenuItemsFromMenuHoy(
    Map<String, dynamic> menuHoy,
    Map<String, dynamic> rootJson,
  ) {
    final menuItems = <MenuItem>[];
    for (final sec in _asListOfMaps(menuHoy['secciones'])) {
      final section = (sec['seccion'] ?? '').toString().toUpperCase();
      for (final plato in _asListOfMaps(sec['platos'])) {
        final tags = _asStringList(plato['etiquetas'])
            .map((t) => t.toLowerCase())
            .toList();
        final category = _mapMenuCategory(
          section,
          tags,
          plato['precioCentavos'],
        );
        if (category == null) continue;
        final priceCents = _asInt(plato['precioCentavos']);
        menuItems.add(
          MenuItem(
            id: (plato['id'] ?? '').toString(),
            name: (plato['nombre'] ?? '').toString(),
            category: category,
            price: priceCents == null ? null : Money.fromCents(priceCents),
            isSoldOut: plato['agotado'] == true,
            imageUrl: plato['fotoUrl']?.toString(),
            isVeggie: tags.any((t) => t.contains('veg')),
          ),
        );
      }
    }
    if (menuItems.isEmpty) {
      final flatPlatos = _asListOfMaps(menuHoy['platos'] ?? rootJson['platos']);
      for (final plato in flatPlatos) {
        final section = (plato['seccion'] ?? plato['tipo'] ?? 'FUERTE')
            .toString()
            .toUpperCase();
        final tags = _asStringList(plato['etiquetas'])
            .map((t) => t.toLowerCase())
            .toList();
        final category = _mapMenuCategory(
          section,
          tags,
          plato['precioCentavos'],
        );
        if (category == null) continue;
        final priceCents = _asInt(plato['precioCentavos']);
        menuItems.add(
          MenuItem(
            id: (plato['id'] ?? '').toString(),
            name: (plato['nombre'] ?? '').toString(),
            category: category,
            price: priceCents == null ? null : Money.fromCents(priceCents),
            isSoldOut: plato['agotado'] == true,
            imageUrl: plato['fotoUrl']?.toString(),
            isVeggie: tags.any((t) => t.contains('veg')),
          ),
        );
      }
    }
    return menuItems;
  }

  /// Filtra registros generados por pruebas automatizadas de QA/CI.
  static bool _isQaTestRestaurant(Map<String, dynamic> item) {
    final name = (item['nombre'] ?? '').toString().trim().toLowerCase();
    final desc = (item['descripcionCorta'] ?? item['descripcion'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    if (name.startsWith('filtro ') ||
        name.startsWith('vitrina perfil') ||
        name.startsWith('test ')) {
      return true;
    }
    if (desc.contains('auditado por la api')) {
      return true;
    }
    return false;
  }

  Restaurant _mapDetailToRestaurant(
    Map<String, dynamic> json,
    List<Map<String, dynamic>> offersRaw,
    LatLng? userPos,
  ) {
    final base = _mapCardToRestaurant(json, userPos);

    final menuHoy = _asMap(json['menuHoy']);
    final menuItems = _parseMenuItemsFromMenuHoy(menuHoy, json);
    final published = _isMenuPublishedJson(json, menuHoy, menuItems);

    final planesRaw = _asListOfMaps(json['planes']);
    final plans = <PlanTemplate>[];
    double? bestPerLunch;
    for (final p in planesRaw) {
      final lunches = (_asInt(p['almuerzos']) ?? 1).clamp(1, 500);
      final priceCents = _asInt(p['precioCentavos']) ?? 0;
      final tpl = PlanTemplate(
        id: (p['id'] ?? '').toString(),
        restaurantId: base.id,
        type: _capitalizeTag((p['tipo'] ?? 'Mensual').toString()),
        name: (p['nombre'] ?? '').toString(),
        lunches: lunches,
        priceCents: priceCents,
        validityDays: _asInt(p['vigenciaDias']) ?? 30,
      );
      plans.add(tpl);
      _planCache[tpl.id] = tpl;
      _planIncludesByName[tpl.name] = _asStringList(p['incluye']);
      final unitDollars = Money.fromCents((priceCents / lunches).round());
      if (bestPerLunch == null || unitDollars < bestPerLunch) {
        bestPerLunch = unitDollars;
      }
    }
    _plansByRestaurantCache[base.id] = plans;

    final offers = <RestaurantOffer>[];
    for (final o in offersRaw) {
      final estado = (o['estado'] ?? '').toString();
      if (estado == 'CERRADA' || estado == 'EXPIRADA') continue;
      final discount = _asInt(o['descuentoPorcentaje']) ?? 0;
      final title = (o['titulo'] ?? '').toString();
      final stockLeft = _asInt(o['stockRestante']) ?? 0;
      offers.add(
        RestaurantOffer(
          id: (o['id'] ?? '').toString(),
          restaurantId: base.id,
          title: title,
          badge: discount > 0 ? '-$discount% · $title' : title,
          price: _asInt(o['precioCentavos']) != null
              ? Money.fromCents(_asInt(o['precioCentavos'])!)
              : null,
          originalPrice: _asInt(o['precioOriginalCentavos']) != null
              ? Money.fromCents(_asInt(o['precioOriginalCentavos'])!)
              : null,
          slotsLeft: stockLeft,
          availableNow: estado == 'VIGENTE' && stockLeft > 0,
          appliesToday: estado == 'VIGENTE',
          reservable: false,
          endsAt: DateTime.tryParse((o['expiraEn'] ?? '').toString()),
        ),
      );
    }

    final horarios = _asListOfMaps(json['horarios']);
    final serverSchedule = _formatTodaySchedule(horarios);
    final schedule = RestaurantScheduleStore.instance
        .resolveHours(base.id, fallbackSchedule: serverSchedule)
        .scheduleLabel;

    final mains = menuItems.where((m) => m.category == 'Plato Fuerte').toList();
    final soups = menuItems.where((m) => m.category == 'Sopa').toList();
    final drinks = menuItems.where((m) => m.category == 'Bebida').toList();
    final desserts = menuItems.where((m) => m.category == 'Postre').toList();

    final featuredMain =
        mains.where((m) => !m.isSoldOut).firstOrNull ??
        mains.firstOrNull ??
        soups.where((m) => !m.isSoldOut).firstOrNull ??
        soups.firstOrNull;

    final detailed = Restaurant(
      id: base.id,
      slug: base.slug,
      name: base.name,
      description: base.description,
      address: base.address,
      zone: base.zone,
      rating: base.rating,
      distanceKm: base.distanceKm,
      distanceMeters: base.distanceMeters,
      imageUrl: base.imageUrl,
      logoUrl: base.logoUrl,
      singleLunchPrice: base.singleLunchPrice,
      planLunchPrice: bestPerLunch ?? base.planLunchPrice,
      occupancy: base.occupancy,
      isOpen: base.isOpen,
      status: base.status,
      openNow: base.openNow,
      menuSoldOut: base.menuSoldOut,
      categories: base.categories,
      todayMenu: menuItems,
      featuredDish: featuredMain?.name ?? base.featuredDish,
      hasPlan: plans.isNotEmpty,
      offers: offers,
      schedule: schedule,
      tags: base.tags,
      juice:
          drinks.where((m) => !m.isSoldOut).firstOrNull?.name ??
          drinks.firstOrNull?.name ??
          '',
      dessert:
          desserts.where((m) => !m.isSoldOut).firstOrNull?.name ??
          desserts.firstOrNull?.name ??
          '',
      takeawaySurcharge: base.takeawaySurcharge,
      latitude: base.latitude,
      longitude: base.longitude,
      fullUntil: base.fullUntil,
      seats: base.seats,
    );

    final availability = base.menuSoldOut
        ? MenuAvailabilityState.agotadoTotal
        : (!published
              ? MenuAvailabilityState.sinPublicar
              : (menuItems.isEmpty
                    ? MenuAvailabilityState.disponible
                    : detailed.menuAvailabilityState));
    _todayMenuAvailabilityByRest[base.id] = availability;
    _todayMenuPublishedByRest[base.id] =
        availability == MenuAvailabilityState.disponible;
    _restaurantCache[base.id] = detailed;
    return detailed;
  }

  ActiveOrder _mapPedidoToActiveOrder(Map<String, dynamic> json) {
    final id = (json['id'] ?? '').toString();
    final numero = (json['numero'] ?? '').toString();
    if (id.isNotEmpty && numero.isNotEmpty) {
      _orderIdByNumber[numero] = id;
    }

    final rest = _asMap(json['restaurante']);
    final restId = (rest['id'] ?? '').toString();
    final cachedRest = _restaurantCache[restId];

    final almuerzo = json['almuerzo'] is Map ? _asMap(json['almuerzo']) : null;
    final platos = almuerzo != null
        ? _asListOfMaps(almuerzo['platos'])
        : const <Map<String, dynamic>>[];

    String? soup;
    String? main;
    final parts = <String>[];
    for (final p in platos) {
      final name = (p['nombre'] ?? '').toString();
      final sec = (p['seccion'] ?? '').toString().toUpperCase();
      if (sec == 'SOPA' && soup == null) soup = name;
      if (sec == 'FUERTE' && main == null) main = name;
      if (name.isNotEmpty) parts.add(name);
    }

    final extras = _asListOfMaps(json['extras']);
    for (final e in extras) {
      final name = (e['nombre'] ?? '').toString();
      if (name.isNotEmpty) parts.add(name);
    }
    for (final c in _asListOfMaps(json['cartaItems'])) {
      final name = (c['nombre'] ?? c['plato']?['nombre'] ?? '').toString();
      final qty = _asInt(c['cantidad']) ?? 1;
      if (name.isNotEmpty) parts.add(qty > 1 ? '${qty}x $name' : name);
    }

    final estado = (json['estado'] ?? 'EN_CAMINO').toString().toUpperCase();
    final status = switch (estado) {
      'CANJEADA' => 'LISTO',
      'SERVIDA' || 'ENTREGADA' || 'FINALIZADA' => 'ENTREGADO',
      _ => 'PREPARANDO',
    };

    final takeaway = json['paraLlevar'] == true;
    final cotizacion = _parseCotizacion(json['cotizacion']);
    final cartaFromQuote = cotizacion == null
        ? const <OrderQuoteLine>[]
        : cotizacion.lineas
              .where(
                (l) =>
                    l.tipo != 'ALMUERZO' &&
                    l.tipo != 'OFERTA' &&
                    l.omitida == null,
              )
              .toList();
    final cartaLines = cartaFromQuote.isNotEmpty
        ? cartaFromQuote
        : _asListOfMaps(json['cartaItems']).map((c) {
            final name = (c['nombre'] ?? c['plato']?['nombre'] ?? '')
                .toString();
            final qty = _asInt(c['cantidad']) ?? 1;
            final unitCents =
                _asInt(c['precioCentavos'] ?? c['precioUnitarioCentavos']) ?? 0;
            final subtotal = _asInt(c['subtotalCentavos']) ?? (unitCents * qty);
            return OrderQuoteLine(
              ref: 'carta-${c['platoId'] ?? c['id'] ?? name}',
              tipo: (c['categoria'] ?? c['tipo'] ?? 'A_LA_CARTA')
                  .toString()
                  .toUpperCase(),
              nombre: name,
              platoId: (c['platoId'] ?? c['plato']?['id'])?.toString(),
              cantidad: qty,
              precioUnitarioCentavos: unitCents,
              subtotalCentavos: subtotal,
              recargoCentavos: 0,
              fuente: 'CAJA',
              cubiertoPorPlanCentavos: 0,
              porCobrarCentavos: subtotal,
            );
          }).toList();

    final hasAlmuerzo = almuerzo != null;
    final esSoloCarta = !hasAlmuerzo && cartaLines.isNotEmpty;

    // Fuente única de verdad financiera y de plan: `cotizacion` (nunca
    // `almuerzo.cubiertoPorPlan` ni `totalCentavos` congelados).
    final hasPlanLineInQuote =
        cotizacion != null &&
        cotizacion.lineas.any(
          (l) => l.fuente.trim().toUpperCase() == 'PLAN' && l.omitida == null,
        );
    final planCreditsUsed = cotizacion?.planCreditsUsed ?? 0;
    final hasPlan = !esSoloCarta && (hasPlanLineInQuote || planCreditsUsed > 0);
    final recargoCents = cotizacion != null
        ? cotizacion.recargoCentavos
        : (_asInt(json['recargoLlevarCentavos']) ??
              Money.toCents(cachedRest?.takeawaySurcharge ?? 0.25));
    final rawBaseCents = _asInt(almuerzo?['precioCentavos']) ?? 0;
    final baseCents = rawBaseCents > 0
        ? rawBaseCents
        : Money.toCents(cachedRest?.singleLunchPrice ?? 3.00);
    final saldoCentavos =
        cotizacion?.saldoPorCobrarCentavos ??
        (_asInt(json['cashToCollectCents']) ?? 0);

    final orderNum = numero.isEmpty ? id : numero;
    final rawQr = (json['qr'] ?? '').toString().trim();
    final isPlanQr =
        rawQr.startsWith('BCD1.') ||
        rawQr.startsWith('BCD-PLN-') ||
        rawQr.startsWith('PLN-');
    final soloCartaQr = 'BCD-ORD-${id.isNotEmpty ? id : orderNum}';
    final resolvedQr = esSoloCarta
        ? ((rawQr.isEmpty || isPlanQr) ? soloCartaQr : rawQr)
        : (rawQr.isNotEmpty ? rawQr : id);
    final hasOffer =
        almuerzo?['ofertaId'] != null ||
        (json['ofertas'] is List && (json['ofertas'] as List).isNotEmpty) ||
        (cotizacion?.lineas.any((l) => l.tipo == 'OFERTA') ?? false);
    if (orderNum.isNotEmpty) {
      if (hasOffer) {
        _flashOrderNumbers.add(orderNum);
      } else {
        _flashOrderNumbers.remove(orderNum);
      }
    }
    final rawEta = json['horaEstimada'] ?? json['horaLlegada'];
    final etaDt = rawEta != null ? DateTime.tryParse(rawEta.toString()) : null;
    final createdDt = DateTime.tryParse((json['creadoEn'] ?? '').toString());
    final etaLabel =
        _estimatedArrivalByOrderNumber[orderNum] ??
        (etaDt != null
            ? _formatEcuadorTime(etaDt)
            : (createdDt != null
                  ? _formatEcuadorTime(
                      createdDt.toUtc().add(const Duration(minutes: 15)),
                    )
                  : null));

    return ActiveOrder(
      id: id.isEmpty ? null : id,
      restaurantId: restId.isEmpty ? null : restId,
      orderNumber: orderNum,
      status: status,
      rawEstado: estado,
      restaurantName: (rest['nombre'] ?? '').toString(),
      qrPayload: resolvedQr,
      detail: parts.join(' · '),
      soup: soup,
      main: main,
      takeaway: takeaway,
      takeawaySurcharge: Money.fromCents(recargoCents),
      singleLunchPrice: Money.fromCents(baseCents),
      basePriceCents: baseCents,
      takeawaySurchargeCents: recargoCents,
      totalCents: saldoCentavos,
      estimatedArrivalLabel: etaLabel,
      hasPlan: hasPlan,
      planCreditsUsed: planCreditsUsed,
      cashToCollectCents: saldoCentavos,
      balancePaymentChannel: json['balancePaymentChannel']?.toString(),
      expiresAt: DateTime.tryParse((json['venceEn'] ?? '').toString()),
      hasAlmuerzo: hasAlmuerzo,
      cartaItems: cartaLines,
      cotizacion: cotizacion,
      paidAmount: status == 'ENTREGADO' ? Money.fromCents(saldoCentavos) : null,
    );
  }

  ActivityItem _mapConsumoToActivity(Map<String, dynamic> item) {
    final rest = _asMap(item['restaurante']);
    final plan = _asMap(item['plan']);
    final reverted = item['revertido'] == true;
    final takeaway = item['paraLlevar'] == true;
    final dt = DateTime.tryParse(
      (item['fecha'] ?? item['creadoEn'] ?? '').toString(),
    );
    final when = _formatEcuadorDateShort(
      dt,
      fallbackDate: item['fechaLocal']?.toString(),
    );
    final planName = (plan['nombre'] ?? 'Almuerzo').toString();
    final stateLabel = reverted ? 'Anulado' : 'Completado';
    final detail =
        '$when · $planName${takeaway ? ' · Para llevar' : ''} · $stateLabel';

    return ActivityItem(
      id: (item['id'] ?? '').toString(),
      name: (rest['nombre'] ?? '').toString(),
      detail: detail,
      value: reverted ? '+1 devuelto' : '-1 almuerzo',
      positive: reverted,
      kind: 'lunch',
    );
  }

  ActivityItem _mapPedidoToActivity(
    Map<String, dynamic> item,
    DateTime utcTimestamp,
  ) {
    final id = (item['id'] ?? '').toString();
    final numero = (item['numero'] ?? '').toString();
    final rest = _asMap(item['restaurante']);
    final takeaway = item['paraLlevar'] == true;
    final cotizacion = _parseCotizacion(item['cotizacion']);
    final planCreditsUsed = cotizacion?.planCreditsUsed ?? 0;
    final paidCents = cotizacion?.saldoPorCobrarCentavos ?? 0;

    final when = _formatEcuadorDateShort(
      utcTimestamp,
      fallbackDate: item['fecha']?.toString(),
    );
    final orderLabel = numero.isNotEmpty ? 'Orden #$numero' : 'Orden';
    final detail =
        '$when · $orderLabel${takeaway ? ' · Para llevar' : ''} · Completado';

    String formatMoneyCents(int cents) {
      final dollars = (cents / 100.0).toStringAsFixed(2).replaceAll('.', ',');
      return '\$$dollars';
    }

    final valueLabel = planCreditsUsed > 0 && paidCents > 0
        ? '-1 plan · ${formatMoneyCents(paidCents)}'
        : (planCreditsUsed > 0 ? '-1 almuerzo' : formatMoneyCents(paidCents));

    return ActivityItem(
      id: 'ord:$id',
      name: (rest['nombre'] ?? 'Restaurante').toString(),
      detail: detail,
      value: valueLabel,
      positive: false,
      kind: planCreditsUsed > 0 && paidCents <= 0 ? 'lunch' : 'order',
    );
  }

  ConsumptionRecord _mapConsumoToRecord(
    Map<String, dynamic> item,
    String passId,
  ) {
    final rest = _asMap(item['restaurante']);
    final plan = _asMap(item['plan']);
    final reverted = item['revertido'] == true;
    final takeaway = item['paraLlevar'] == true;
    final planName = (plan['nombre'] ?? 'Almuerzo').toString();

    return ConsumptionRecord(
      id: (item['id'] ?? '').toString(),
      passId: (plan['id'] ?? passId).toString(),
      restaurantName: (rest['nombre'] ?? '').toString(),
      restaurantId: (rest['id'] ?? '').toString(),
      date:
          DateTime.tryParse((item['fecha'] ?? '').toString()) ?? DateTime.now(),
      description: '$planName${takeaway ? ' · Para llevar' : ''}',
      lunchesUsed: 1,
      remainingAfter: 0,
      status: reverted ? 'Anulado' : 'Validado',
    );
  }

  String _computePassStatus({
    required int remaining,
    required int? daysLeft,
    required DateTime expiresAt,
  }) {
    if (remaining <= 0) return 'AGOTADO';
    final effectiveDays =
        daysLeft ?? expiresAt.difference(DateTime.now()).inDays;
    if (effectiveDays < 0 || DateTime.now().isAfter(expiresAt)) {
      return 'VENCIDO';
    }
    if (remaining <= 3 || effectiveDays <= 3) return 'POR_VENCER';
    return 'ACTIVO';
  }

  DateTime? _parseEndOfDayEcuador(String? ymd) {
    if (ymd == null || ymd.isEmpty) return null;
    return DateTime.tryParse('${ymd.trim()}T23:59:59-05:00');
  }

  int? _computeDistanceMeters(LatLng? userPos, double? lat, double? lng) {
    if (!LocationService.isValidCoordinate(lat, lng)) return null;
    final origin = userPos ?? LocationService.fallbackPuce;
    return LocationService.meters(origin, LatLng(lat!, lng!));
  }

  String _mapOccupancy(String? nivel) => switch (nivel?.toUpperCase()) {
    'CERRADO' => 'CERRADO',
    'LLENO' => 'LLENO',
    'MODERADO' || 'MOVIDO' || 'CONCURRIDO' => 'MOVIDO',
    _ => 'LIBRE',
  };

  String? _mapMenuCategory(
    String section,
    List<String> lowerTags,
    Object? precioCentavos,
  ) {
    return switch (section) {
      'SOPA' => 'Sopa',
      'FUERTE' || 'SEGUNDO' || 'PLATO_FUERTE' => 'Plato Fuerte',
      'BEBIDA' || 'JUGO' => 'Bebida',
      'POSTRE' => 'Postre',
      'ADICIONAL' =>
        (lowerTags.contains('desayuno') && precioCentavos != null)
            ? 'Desayuno'
            : null,
      _ => null,
    };
  }

  String _formatTodaySchedule(List<Map<String, dynamic>> horarios) {
    if (horarios.isEmpty) return RestaurantScheduleHours.defaults.scheduleLabel;
    final todayIso = EcuadorTime.now().weekday;
    final match =
        horarios.where((h) => _asInt(h['diaSemana']) == todayIso).firstOrNull ??
        horarios.first;
    final open = (match['abre'] ?? RestaurantScheduleHours.defaultOpenTime)
        .toString();
    final close = (match['cierra'] ?? RestaurantScheduleHours.defaultCloseTime)
        .toString();
    return '$open - $close';
  }

  String _formatEcuadorTime(DateTime? utc) {
    if (utc == null) return '12:30';
    final ec = utc.toUtc().subtract(const Duration(hours: 5));
    return '${ec.hour.toString().padLeft(2, '0')}:${ec.minute.toString().padLeft(2, '0')}';
  }

  String _formatEcuadorDateShort(DateTime? utc, {String? fallbackDate}) {
    const months = [
      'ene',
      'feb',
      'mar',
      'abr',
      'may',
      'jun',
      'jul',
      'ago',
      'sep',
      'oct',
      'nov',
      'dic',
    ];
    if (utc != null) {
      final ec = utc.toUtc().subtract(const Duration(hours: 5));
      final nowEc = EcuadorTime.now();
      final isToday =
          ec.year == nowEc.year &&
          ec.month == nowEc.month &&
          ec.day == nowEc.day;
      final hm =
          '${ec.hour.toString().padLeft(2, '0')}:${ec.minute.toString().padLeft(2, '0')}';
      if (isToday) return 'Hoy, $hm';
      return '${ec.day} ${months[ec.month - 1]}, $hm';
    }
    return fallbackDate ?? '';
  }

  String _capitalizeTag(String raw) {
    final t = raw.trim().toLowerCase();
    if (t.isEmpty) return '';
    return '${t[0].toUpperCase()}${t.substring(1)}';
  }

  Map<String, dynamic> _asMap(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return const {};
  }

  List<Map<String, dynamic>> _asListOfMaps(Object? value) {
    if (value is! List) return const [];
    return value.whereType<Map>().map(_asMap).toList();
  }

  List<String> _asStringList(Object? value) {
    if (value is! List) return const [];
    return value.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  }

  int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  double? _asDouble(Object? value) {
    if (value is double) return value;
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '');
  }
}
