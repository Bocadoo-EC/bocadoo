import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Horario de atención diario (apertura y cierre en formato `HH:mm`, zona horaria Ecuador UTC-5).
@immutable
class RestaurantScheduleHours {
  static const String defaultOpenTime = '12:00';
  static const String defaultCloseTime = '15:30';

  final String openTime;
  final String closeTime;

  const RestaurantScheduleHours({
    this.openTime = defaultOpenTime,
    this.closeTime = defaultCloseTime,
  });

  static const RestaurantScheduleHours defaults = RestaurantScheduleHours();

  String get scheduleLabel => '$openTime - $closeTime';

  int get openMinutes => _toMinutes(openTime) ?? (12 * 60);
  int get closeMinutes => _toMinutes(closeTime) ?? (15 * 60 + 30);

  /// Evalúa si [ecuadorNow] (hora local Ecuador UTC-5) está dentro de `[openTime, closeTime]`.
  bool isOpenAt(DateTime ecuadorNow) {
    final nowMin = ecuadorNow.hour * 60 + ecuadorNow.minute;
    final openMin = openMinutes;
    final closeMin = closeMinutes;
    if (closeMin >= openMin) {
      return nowMin >= openMin && nowMin <= closeMin;
    }
    // Soporte para horarios que cruzan medianoche.
    return nowMin >= openMin || nowMin <= closeMin;
  }

  /// Devuelve `true` si la hora de llegada (`hour:minute`) supera la hora de cierre
  /// configurada por el restaurante cuando la hora actual aún está dentro de la
  /// jornada (evita bloquear pedidos si el local sigue abierto con menú publicado
  /// después de la hora de cierre por defecto).
  bool exceedsCloseTime(int hour, int minute, {DateTime? nowEcuador}) {
    final now = nowEcuador ??
        DateTime.now().toUtc().subtract(const Duration(hours: 5));
    final nowMin = now.hour * 60 + now.minute;
    final targetMin = hour * 60 + minute;
    final openMin = openMinutes;
    final closeMin = closeMinutes;
    if (closeMin >= openMin) {
      if (nowMin > closeMin) return false;
      return targetMin > closeMin;
    }
    // Horario nocturno que cruza medianoche: solo excede entre cierre y apertura.
    return targetMin > closeMin && targetMin < openMin;
  }

  bool exceedsCloseAt(DateTime ecuadorTime, {DateTime? nowEcuador}) =>
      exceedsCloseTime(
        ecuadorTime.hour,
        ecuadorTime.minute,
        nowEcuador: nowEcuador,
      );

  static int? _toMinutes(String hhmm) {
    final parts = hhmm.trim().split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return null;
    }
    return h * 60 + m;
  }

  /// Parsea cadenas como `'12:00 - 15:30'` o `'11:30-16:00'`.
  static RestaurantScheduleHours? tryParseSchedule(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final match = RegExp(r'(\d{1,2}:\d{2})\s*[-–]\s*(\d{1,2}:\d{2})')
        .firstMatch(raw.trim());
    if (match == null) return null;
    final open = _normalizeHhmm(match.group(1)!);
    final close = _normalizeHhmm(match.group(2)!);
    if (open == null || close == null) return null;
    return RestaurantScheduleHours(openTime: open, closeTime: close);
  }

  static String? _normalizeHhmm(String raw) {
    final parts = raw.trim().split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return null;
    }
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  }

  @override
  bool operator ==(Object other) =>
      other is RestaurantScheduleHours &&
      other.openTime == openTime &&
      other.closeTime == closeTime;

  @override
  int get hashCode => Object.hash(openTime, closeTime);
}

/// Persistencia local por `restaurantId` y sincronización en vivo del horario
/// configurado por el Dueño en Ajustes hacia las tarjetas de `Dónde comer`.
class RestaurantScheduleStore extends ChangeNotifier {
  RestaurantScheduleStore._();
  static final RestaurantScheduleStore instance = RestaurantScheduleStore._();

  static const _prefix = 'bocadoo_rest_hours_v1_';

  final Map<String, RestaurantScheduleHours> _byRestaurant = {};
  bool _preloaded = false;

  Future<void> preloadAll() async {
    if (_preloaded) return;
    _preloaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      var changed = false;
      for (final key in prefs.getKeys()) {
        if (!key.startsWith(_prefix)) continue;
        final rid = key.substring(_prefix.length);
        if (rid.isEmpty) continue;
        final raw = prefs.getString(key);
        final parsed = RestaurantScheduleHours.tryParseSchedule(raw);
        if (parsed != null && _byRestaurant[rid] != parsed) {
          _byRestaurant[rid] = parsed;
          changed = true;
        }
      }
      if (changed) notifyListeners();
    } catch (_) {}
  }

  Future<RestaurantScheduleHours> loadFor(String restaurantId) async {
    final rid = restaurantId.trim();
    if (rid.isEmpty) return RestaurantScheduleHours.defaults;
    if (_byRestaurant.containsKey(rid)) {
      return _byRestaurant[rid]!;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_prefix$rid');
      final parsed = RestaurantScheduleHours.tryParseSchedule(raw);
      if (parsed != null) {
        _byRestaurant[rid] = parsed;
        notifyListeners();
        return parsed;
      }
    } catch (_) {}
    return RestaurantScheduleHours.defaults;
  }

  /// Devuelve el horario personalizado guardado para [restaurantId], si existe.
  RestaurantScheduleHours? getCustomSync(String restaurantId) =>
      _byRestaurant[restaurantId.trim()];

  /// Resuelve el horario efectivo de un restaurante:
  /// 1. Horario configurado localmente por el dueño para ese `restaurantId`.
  /// 2. Horario proveniente del servidor (`fallbackSchedule`, ej. `'12:00 - 15:30'`).
  /// 3. Por defecto `12:00 - 15:30`.
  RestaurantScheduleHours resolveHours(
    String restaurantId, {
    String? fallbackSchedule,
  }) {
    final custom = _byRestaurant[restaurantId.trim()];
    if (custom != null) return custom;
    final fromServer =
        RestaurantScheduleHours.tryParseSchedule(fallbackSchedule);
    if (fromServer != null) return fromServer;
    return RestaurantScheduleHours.defaults;
  }

  /// Guarda el horario configurado por el Dueño y notifica en vivo a la UI.
  Future<void> save(
    String restaurantId, {
    required String openTime,
    required String closeTime,
  }) async {
    final rid = restaurantId.trim();
    if (rid.isEmpty) return;
    final hours = RestaurantScheduleHours(
      openTime: openTime,
      closeTime: closeTime,
    );
    _byRestaurant[rid] = hours;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_prefix$rid', hours.scheduleLabel);
    } catch (_) {}
  }
}
