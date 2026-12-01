import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/config/app_mode.dart';
import '../../../core/contracts/models.dart';
import '../../../core/contracts/qr_parser.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/formatters.dart';
import 'customer_controller.dart';
import 'customer_widgets.dart' show formatCents;
import 'social_widgets.dart';

/// C8 · Estado del pedido con línea de tiempo visual (Heurísticas de Nielsen),
/// QR limpio e instrucción única contextual.
class OrderStatusSheet extends ConsumerStatefulWidget {
  const OrderStatusSheet({super.key, required this.orderId});

  final String orderId;

  @override
  ConsumerState<OrderStatusSheet> createState() => _OrderStatusSheetState();
}

class _OrderStatusSheetState extends ConsumerState<OrderStatusSheet> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final controller = ref.watch(customerControllerProvider);
    final activeOrder = controller.state.activeOrder;
    final expiredCandidate = controller.state.expiredOrder;
    final order = (activeOrder != null && activeOrder.orderNumber == widget.orderId)
        ? activeOrder
        : ((expiredCandidate != null &&
                expiredCandidate.orderNumber == widget.orderId)
            ? expiredCandidate
            : null);
    final found = order != null;

    return SizedBox(
      height: MediaQuery.sizeOf(context).height * (found ? 0.88 : 0.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Text(
              'Tu pedido',
              style: (textTheme.headlineMedium ?? const TextStyle()).copyWith(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                color: colors.onSurface,
              ),
            ),
          ),
          Expanded(
            child: found
                ? _content(order, controller)
                : SocialEmpty(
                    icon: Icons.schedule_rounded,
                    title: 'Sin pedidos hoy',
                    message: 'Elige un local para almorzar.',
                    actionLabel: 'Ver locales',
                    onAction: () {
                      final router = GoRouter.of(context);
                      router.pop();
                      router.go('/customer/restaurants');
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _content(ActiveOrder order, CustomerController controller) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    final textTheme = Theme.of(context).textTheme;
    final left = order.expiresAt?.difference(DateTime.now().toUtc());
    final expired = order.estaExpiradoLocalmente || (left != null && left.isNegative);
    final deadlineLabel = order.expiresAt != null
        ? EcuadorTime.formatHhmm(order.expiresAt!)
        : order.estimatedArrivalLabel;

    if (expired) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: colors.errorContainer,
              borderRadius: BorderRadius.circular(AppTheme.cardRadius),
              border: Border.all(
                color: colors.error.withValues(alpha: 0.35),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    SocialBadge(
                      label: 'Orden #${order.orderNumber}',
                      background: colors.error,
                      foreground: colors.onError,
                    ),
                    const Spacer(),
                    SocialBadge(
                      label: 'Orden Expirada',
                      icon: Icons.timer_off_rounded,
                      background: colors.surface,
                      foreground: b.danger,
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Icon(
                  Icons.qr_code_2_rounded,
                  size: 56,
                  color: colors.onErrorContainer.withValues(alpha: 0.45),
                ),
                const SizedBox(height: 10),
                Text(
                  'Orden Expirada',
                  textAlign: TextAlign.center,
                  style: (textTheme.titleLarge ?? const TextStyle()).copyWith(
                    fontSize: 20,
                    fontWeight: FontWeight.w900,
                    color: colors.onErrorContainer,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  deadlineLabel != null && deadlineLabel.isNotEmpty
                      ? 'Esta preorden en ${order.restaurantName} superó su hora límite ($deadlineLabel UTC-5). El código QR fue bloqueado.'
                      : 'Esta preorden en ${order.restaurantName} expiró y su código QR fue bloqueado.',
                  textAlign: TextAlign.center,
                  style: (textTheme.bodyMedium ?? const TextStyle()).copyWith(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                    color: colors.onErrorContainer,
                  ),
                ),
                const SizedBox(height: 18),
                ElevatedButton.icon(
                  onPressed: () async {
                    final router = GoRouter.of(context);
                    await controller.dismissExpiredOrder();
                    if (!context.mounted) return;
                    router.pop();
                    router.go('/customer/restaurants');
                  },
                  icon: const Icon(Icons.restaurant_menu_rounded),
                  label: const Text('Hacer nuevo pedido'),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final countdown = left == null
        ? null
        : '${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')}';

    final isSoloCarta = order.esSoloCarta;
    final effectiveHasPlan = !isSoloCarta && order.usaPlan;
    final cashToPay = order.montoAPagarCentavos;
    final extraCashOnly = effectiveHasPlan ? cashToPay : 0;

    final isReady = order.status == 'LISTO' || order.status == 'ENTREGADO';
    final currentStep = isReady ? 2 : 1; // 0: Recibida, 1: En cocina, 2: Lista/En caja

    final String contextualRule;
    final IconData contextualIcon;
    final Color contextualBg;
    final Color contextualFg;
    if (isSoloCarta) {
      contextualIcon = Icons.restaurant_menu_rounded;
      contextualBg = colors.primaryContainer.withValues(alpha: 0.65);
      contextualFg = colors.onPrimaryContainer;
      contextualRule =
          'SOLO CARTA · NO DESCUENTA PLAN. Cancela ${formatCents(cashToPay)} en caja al retirar.';
    } else if (effectiveHasPlan && extraCashOnly <= 0) {
      contextualIcon = Icons.verified_rounded;
      contextualBg = b.successContainer.withValues(alpha: 0.72);
      contextualFg = b.onSuccessContainer;
      contextualRule =
          '1 Almuerzo (Cubierto por Plan). Presenta este QR en caja.';
    } else if (effectiveHasPlan && extraCashOnly > 0) {
      contextualIcon = Icons.payments_outlined;
      contextualBg = colors.primaryContainer.withValues(alpha: 0.65);
      contextualFg = colors.onPrimaryContainer;
      contextualRule =
          '1 Almuerzo (Cubierto por Plan) · Saldo a pagar en caja: ${formatCents(extraCashOnly)}.';
    } else {
      contextualIcon = Icons.payments_outlined;
      contextualBg = colors.primaryContainer.withValues(alpha: 0.65);
      contextualFg = colors.onPrimaryContainer;
      contextualRule =
          'Presenta este QR en caja y cancela ${formatCents(cashToPay)} en efectivo o transferencia.';
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        // Tarjeta superior: cabecera + línea de tiempo + resumen compacto
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppTheme.cardRadius),
            border: Border.all(color: colors.outlineVariant),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Theme.of(context).scaffoldBackgroundColor,
                colors.primaryContainer.withValues(alpha: 0.55),
              ],
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SocialBadge(
                    label: isSoloCarta
                        ? 'Orden a la Carta #${order.orderNumber}'
                        : 'Orden #${order.orderNumber}',
                    background: colors.primary,
                    foreground: colors.onPrimary,
                  ),
                  if (isSoloCarta)
                    SocialBadge(
                      label: 'SOLO CARTA · NO DESCUENTA PLAN',
                      background: colors.secondaryContainer,
                      foreground: colors.onSecondaryContainer,
                    ),
                  SocialBadge(
                    label: countdown == null
                        ? (deadlineLabel != null
                            ? 'Vence $deadlineLabel'
                            : 'Activa')
                        : 'Vence en $countdown',
                    icon: Icons.schedule_rounded,
                    background: colors.surface,
                    foreground: colors.primary,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                order.restaurantName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: (textTheme.titleLarge ?? const TextStyle()).copyWith(
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 14),
              _OrderStatusTimeline(
                currentStep: currentStep,
                isDoneFinal: order.isDelivered,
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (order.soup != null && order.soup!.trim().isNotEmpty)
                      _SummaryRow(
                        icon: Icons.soup_kitchen_outlined,
                        label: 'Sopa',
                        value: order.soup!,
                      ),
                    if (order.main != null && order.main!.trim().isNotEmpty)
                      _SummaryRow(
                        icon: Icons.dinner_dining_outlined,
                        label: 'Segundo',
                        value: order.main!,
                      ),
                    if (order.cartaItems.isNotEmpty)
                      _SummaryRow(
                        icon: Icons.restaurant_menu_rounded,
                        label: isSoloCarta ? 'Ítems a la carta' : 'Carta / Extras',
                        value: order.cartaItems
                            .map((c) => c.cantidad > 1
                                ? '${c.cantidad}x ${c.nombre}'
                                : c.nombre)
                            .join(', '),
                      )
                    else if ((order.soup == null || order.soup!.trim().isEmpty) &&
                        (order.main == null || order.main!.trim().isEmpty) &&
                        order.detail.trim().isNotEmpty)
                      _SummaryRow(
                        icon: Icons.restaurant_menu_rounded,
                        label: 'Pedido',
                        value: order.detail,
                      ),
                    _SummaryRow(
                      icon: order.takeaway
                          ? Icons.takeout_dining_outlined
                          : Icons.restaurant_rounded,
                      label: 'Modalidad',
                      value: order.takeaway
                          ? 'Para llevar (+${formatCents(order.effectiveSurchargeCents)})'
                          : 'Para comer en el local',
                    ),
                    if (order.estimatedArrivalLabel != null &&
                        order.estimatedArrivalLabel!.trim().isNotEmpty)
                      _SummaryRow(
                        icon: Icons.access_time_rounded,
                        label: 'Hora estimada',
                        value: deadlineLabel != null &&
                                deadlineLabel != order.estimatedArrivalLabel
                            ? '${order.estimatedArrivalLabel!} · Límite $deadlineLabel'
                            : order.estimatedArrivalLabel!,
                      ),
                    if (effectiveHasPlan) ...[
                      _SummaryRow(
                        icon: Icons.confirmation_number_outlined,
                        label: 'Plan',
                        value: '1 Almuerzo (Cubierto por Plan)',
                        highlightValue: extraCashOnly <= 0,
                        isLast: extraCashOnly <= 0,
                      ),
                      if (extraCashOnly > 0)
                        _SummaryRow(
                          icon: Icons.payments_outlined,
                          label: 'Saldo a pagar en caja',
                          value: formatCents(extraCashOnly),
                          highlightValue: true,
                          isLast: true,
                        ),
                    ] else
                      _SummaryRow(
                        icon: Icons.payments_outlined,
                        label: isSoloCarta
                            ? 'Saldo a pagar (Solo Carta)'
                            : 'Total en caja',
                        value: formatCents(cashToPay),
                        highlightValue: true,
                        isLast: true,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // Tarjeta central QR limpia (sin píldora duplicada #X)
        Container(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(AppTheme.cardRadius),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            children: [
              Text(
                'Muestra este QR en la caja al llegar',
                textAlign: TextAlign.center,
                style: (textTheme.titleMedium ?? const TextStyle()).copyWith(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: colors.primary,
                ),
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: b.qrBackground,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: SocialQr(
                  value: AppMode.useMock
                      ? BocadooQrParser.generateOrderCode(
                          order.orderNumber,
                          orderId: order.id,
                        )
                      : order.qrPayload,
                  size: 162,
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // Única instrucción contextual (máximo 2 líneas, cero ruido visual)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: contextualBg,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: (effectiveHasPlan && cashToPay <= 0
                      ? b.success
                      : colors.primary)
                  .withValues(alpha: 0.28),
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(contextualIcon, size: 22, color: contextualFg),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  contextualRule,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: (textTheme.bodySmall ?? const TextStyle()).copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                    color: contextualFg,
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 18),

        ElevatedButton(
          onPressed: () => context.pop(),
          child: const Text('Listo, voy al restaurante'),
        ),
      ],
    );
  }
}

class _OrderStatusTimeline extends StatelessWidget {
  const _OrderStatusTimeline({
    required this.currentStep,
    required this.isDoneFinal,
  });

  /// 0 = Recibida, 1 = En cocina, 2 = Lista / En caja.
  final int currentStep;
  final bool isDoneFinal;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    final textTheme = Theme.of(context).textTheme;

    const labels = ['Recibida', 'En cocina', 'Lista / En caja'];

    Widget buildNode(int index) {
      final isCompleted = index < currentStep || (index == 2 && isDoneFinal);
      final isActive = index == currentStep && !isDoneFinal;
      final bg = isCompleted
          ? b.success
          : (isActive ? colors.primary : colors.surface);
      final borderColor = isCompleted
          ? b.success
          : (isActive ? colors.primary : colors.outlineVariant);
      final fg = (isCompleted || isActive) ? colors.onPrimary : colors.onSurfaceVariant;

      return AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
          border: Border.all(color: borderColor, width: isActive ? 2 : 1.5),
          boxShadow: isActive
              ? [
                  BoxShadow(
                    color: colors.primary.withValues(alpha: 0.28),
                    blurRadius: 8,
                  ),
                ]
              : null,
        ),
        child: Center(
          child: isCompleted
              ? Icon(Icons.check_rounded, size: 16, color: fg)
              : (isActive
                  ? Icon(
                      index == 1
                          ? Icons.soup_kitchen_rounded
                          : Icons.notifications_active_rounded,
                      size: 14,
                      color: fg,
                    )
                  : Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: colors.outlineVariant,
                        shape: BoxShape.circle,
                      ),
                    )),
        ),
      );
    }

    Widget buildTrack(bool filled) => Expanded(
          child: Container(
            height: 3,
            margin: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: filled ? b.success : colors.outlineVariant,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
        );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              buildNode(0),
              buildTrack(currentStep >= 1),
              buildNode(1),
              buildTrack(currentStep >= 2),
              buildNode(2),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: List.generate(3, (i) {
            final isActive = i == currentStep && !isDoneFinal;
            final isDone = i < currentStep || (i == 2 && isDoneFinal);
            return Expanded(
              child: Text(
                labels[i],
                textAlign: i == 0
                    ? TextAlign.left
                    : (i == 2 ? TextAlign.right : TextAlign.center),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: (textTheme.labelMedium ?? const TextStyle()).copyWith(
                  fontSize: 11.5,
                  fontWeight: (isActive || isDone) ? FontWeight.w700 : FontWeight.w500,
                  color: isActive
                      ? colors.primary
                      : (isDone ? b.success : colors.onSurfaceVariant),
                ),
              ),
            );
          }),
        ),
      ],
    );
  }
}

class _SummaryRow extends StatelessWidget {
  const _SummaryRow({
    required this.icon,
    required this.label,
    required this.value,
    this.highlightValue = false,
    this.isLast = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool highlightValue;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 16, color: colors.primary),
          ),
          const SizedBox(width: 8),
          Text(
            '$label: ',
            style: (textTheme.bodySmall ?? const TextStyle()).copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: (textTheme.bodyMedium ?? const TextStyle()).copyWith(
                fontSize: 13.5,
                fontWeight: highlightValue ? FontWeight.w800 : FontWeight.w700,
                color: highlightValue ? colors.primary : colors.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
