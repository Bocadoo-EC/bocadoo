import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

/// Servicio de notificaciones locales preventivas para preórdenes y mesas.
///
/// Programa un recordatorio local 5 minutos antes de la hora límite (o 2 minutos
/// antes si el margen elegido es <= 10 min) para que el comensal confirme que
/// va en camino antes de la auto-expiración.
class OrderReminderService {
  OrderReminderService._();

  static final OrderReminderService instance = OrderReminderService._();

  static const String _channelId = 'bocadoo_order_reminders';
  static const String _channelName = 'Recordatorios de pedidos';
  static const String _channelDesc =
      'Avisos preventivos antes de que venza tu orden en Bocadoo';

  static const String _ownerOrdersChannelId = 'bocadoo_owner_orders';
  static const String _ownerOrdersChannelName = 'Pedidos entrantes en caja';
  static const String _ownerOrdersChannelDesc =
      'Alertas inmediatas cuando llega un pedido nuevo a caja';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    try {
      tz_data.initializeTimeZones();
      tz.setLocalLocation(tz.getLocation('America/Guayaquil'));

      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      const darwinInit = DarwinInitializationSettings();
      const settings = InitializationSettings(
        android: androidInit,
        iOS: darwinInit,
      );
      await _plugin.initialize(settings);

      final androidPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidPlugin?.requestNotificationsPermission();
      _initialized = true;
    } catch (_) {
      // En tests unitarios o plataformas sin canal nativo se omite sin fallar.
    }
  }

  int _notificationIdFor(String orderKey) => orderKey.hashCode & 0x7FFFFFFF;

  /// Programa una alerta preventiva antes de [deadlineUtc].
  ///
  /// - Si el margen desde ahora hasta [deadlineUtc] es <= 10 min: avisa 2 min antes.
  /// - Caso contrario: avisa 5 min antes.
  Future<void> scheduleOrderReminder({
    required String orderKey,
    required String restaurantName,
    required DateTime deadlineUtc,
  }) async {
    if (kIsWeb) return;
    if (!_initialized) {
      await init();
    }
    if (!_initialized) return;

    final nowUtc = DateTime.now().toUtc();
    final totalMargin = deadlineUtc.toUtc().difference(nowUtc);
    if (totalMargin <= const Duration(minutes: 1)) return;

    final leadMinutes = totalMargin <= const Duration(minutes: 10) ? 2 : 5;
    final fireAtUtc = deadlineUtc.toUtc().subtract(
      Duration(minutes: leadMinutes),
    );
    if (!fireAtUtc.isAfter(nowUtc)) return;

    final scheduledDate = tz.TZDateTime.from(fireAtUtc, tz.local);
    final body =
        'Tu pedido en $restaurantName vence en $leadMinutes min. '
        'Confirma si vas en camino o se cancelará automáticamente.';

    try {
      await _plugin.zonedSchedule(
        _notificationIdFor(orderKey),
        'Tu pedido en $restaurantName está por vencer',
        body,
        scheduledDate,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            channelDescription: _channelDesc,
            importance: Importance.max,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
      );
    } catch (_) {
      // Silencioso si el sistema bloquea programación de alarmas.
    }
  }

  Future<void> cancelOrderReminder(String orderKey) async {
    if (!_initialized || kIsWeb) return;
    try {
      await _plugin.cancel(_notificationIdFor(orderKey));
    } catch (_) {}
  }

  /// Dispara una notificación local inmediata en el teléfono de Caja cuando
  /// entra cualquier pedido nuevo `EN_CAMINO` (Solo Carta, Preorden, Plan,
  /// Oferta Flash o Grupal).
  Future<void> showOwnerNewOrderNotification({
    required String notificationKey,
    required String title,
    required String body,
  }) async {
    if (kIsWeb) return;
    if (!_initialized) {
      await init();
    }
    if (!_initialized) return;

    try {
      await _plugin.show(
        _notificationIdFor('owner_order:$notificationKey'),
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _ownerOrdersChannelId,
            _ownerOrdersChannelName,
            channelDescription: _ownerOrdersChannelDesc,
            importance: Importance.max,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
      );
    } catch (_) {
      // Silencioso si el dispositivo no permite notificaciones en primer/segundo plano.
    }
  }

  /// Dispara una notificación local inmediata en el teléfono de Caja cuando
  /// entra un pedido Solo a la Carta (`almuerzo == null && cartaItems.isNotEmpty`).
  Future<void> showOwnerNewSoloCartaOrderNotification({
    required String orderKey,
    required String orderNumber,
    required String dinerName,
    required String itemsSummary,
    required String totalFormatted,
    required String arrivalHhmm,
  }) {
    final cleanDiner = dinerName.trim().isEmpty ? 'Comensal' : dinerName.trim();
    final cleanItems =
        itemsSummary.trim().isEmpty ? 'Platos a la carta' : itemsSummary.trim();
    return showOwnerNewOrderNotification(
      notificationKey: orderKey,
      title: '🍽️ Nuevo pedido a la carta · #$orderNumber',
      body:
          '$cleanDiner: $cleanItems · Total $totalFormatted (Llega $arrivalHhmm)',
    );
  }
}
