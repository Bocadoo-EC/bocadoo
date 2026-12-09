import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/config/api_capabilities.dart';
import '../../../core/config/app_mode.dart';
import '../../../core/contracts/models.dart';
import '../../../core/contracts/qr_parser.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/formatters.dart';
import '../../group_orders/presentation/group_order_models.dart';
import '../../group_orders/presentation/group_order_simulation_provider.dart';
import '../domain/feedback_rules.dart';
import 'customer_controller.dart';
import 'customer_widgets.dart';
import 'feedback_card.dart';
import 'widgets/bocadoo_order_card.dart';

/// C1 · Mi Pase: QR del plan, preorden o mesa, sellos y últimos movimientos.
class PaseScreen extends ConsumerStatefulWidget {
  const PaseScreen({super.key});

  @override
  ConsumerState<PaseScreen> createState() => _PaseScreenState();
}

class _PaseScreenState extends ConsumerState<PaseScreen>
    with WidgetsBindingObserver {
  late final CustomerController _controller;
  Timer? _countdownTicker;
  int _lastCelebrationTick = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = ref.read(customerControllerProvider);
    _lastCelebrationTick = _controller.state.redemptionCelebrationTick;
    _countdownTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      _controller.checkLocalOrderExpirationNow();
      setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _controller.onPaseVisibilityChanged(true);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed) {
      _controller.checkLocalOrderExpirationNow();
      _controller.onPaseVisibilityChanged(true, resumedFromBackground: true);
      if (mounted) setState(() {});
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _controller.onPaseVisibilityChanged(false);
    }
  }

  @override
  void dispose() {
    _countdownTicker?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _controller.onPaseVisibilityChanged(false);
    super.dispose();
  }

  void _showRedemptionAnimation(String title, String? subtitle) {
    if (!mounted) return;
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Cerrar confirmación',
      barrierColor: context.colorScheme.scrim.withValues(alpha: 0.45),
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (ctx, anim, _) {
        Future.delayed(const Duration(milliseconds: 3500), () {
          if (ctx.mounted && Navigator.of(ctx).canPop()) {
            Navigator.of(ctx).pop();
          }
        });
        final colors = ctx.colorScheme;
        final b = ctx.bocadooColors;
        return Center(
          child: ScaleTransition(
            scale: CurvedAnimation(parent: anim, curve: Curves.easeOutBack),
            child: Material(
              color: colors.surface,
              borderRadius: BorderRadius.circular(28),
              elevation: 8,
              child: Container(
                width: 296,
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: b.successContainer,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.check_circle_rounded,
                        size: 46,
                        color: b.success,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: colors.onSurface,
                      ),
                    ),
                    if (subtitle != null && subtitle.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        subtitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        onPressed: () {
                          if (Navigator.of(ctx).canPop()) {
                            Navigator.of(ctx).pop();
                          }
                        },
                        child: const Text('Entendido'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(customerControllerProvider);
    return ListenableBuilder(
      listenable: Listenable.merge([
        controller,
        GroupOrderSimulationStore.instance,
      ]),
      builder: (context, _) {
        final s = controller.state;
        if (s.redemptionCelebrationTick > _lastCelebrationTick) {
          _lastCelebrationTick = s.redemptionCelebrationTick;
          final title = s.redemptionCelebrationTitle ?? 'Almuerzo canjeado';
          final subtitle = s.redemptionCelebrationSubtitle;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _showRedemptionAnimation(title, subtitle);
          });
        }
        final hasActiveOrder = s.hasBlockingActiveOrder;
        final activeOrderRestId = hasActiveOrder ? s.activeOrder?.restaurantId : null;
        final hasActivePlanForOrder = hasActiveOrder &&
            activeOrderRestId != null &&
            (s.passFor(activeOrderRestId)?.remainingLunches ?? 0) > 0 &&
            !(s.passFor(activeOrderRestId)?.isExpired ?? true);
        final isSingleActiveOrder = hasActiveOrder &&
            !s.activeOrder!.esSoloCarta &&
            !s.activeOrder!.usaPlan &&
            !hasActivePlanForOrder;
        final activePasses =
            s.passes.where((p) => p.remainingLunches > 0).toList();
        final hasAnyPassOrLive = s.passes.isNotEmpty ||
            hasActiveOrder ||
            s.expiredOrder != null ||
            s.activeTable != null ||
            s.pendingPlanRequests.isNotEmpty;
        if (!hasAnyPassOrLive &&
            (s.isLoading || s.status == CustomerStatus.initial)) {
          return const _PaseSkeleton();
        }
        if (!hasAnyPassOrLive && s.isError) {
          return CustomerErrorView(
            title: 'Error al cargar pase',
            message: s.errorMessage ?? 'No pudimos cargar tu pase.',
            onRetry: controller.loadDashboard,
          );
        }
        final stampRestaurantId = s.currentPass?.restaurantId;
        return RefreshIndicator(
          onRefresh: () => controller.loadDashboard(silent: true),
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              16,
              MediaQuery.paddingOf(context).top + 12,
              16,
              96,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _WalletTopBar(state: s),
                if (s.consumptionNotice != null) ...[
                  const SizedBox(height: 10),
                  _ConsumptionConfirmedBanner(
                    message: s.consumptionNotice!,
                    onDismiss: controller.clearConsumptionNotice,
                  ),
                ],
                if (s.expiredOrder != null) ...[
                  const SizedBox(height: 10),
                  _ExpiredOrderBanner(
                    order: s.expiredOrder!,
                    onNewOrder: () async {
                      await controller.dismissExpiredOrder();
                      if (context.mounted) {
                        context.go('/customer/restaurants');
                      }
                    },
                    onDismiss: controller.dismissExpiredOrder,
                  ),
                ],
                const SizedBox(height: 14),
                _WalletDeck(
                  state: s,
                  controller: controller,
                  activePasses: activePasses,
                  showYellowDiscover: !isSingleActiveOrder,
                ),
                if (shouldShowFeedback(
                  s.pendingFeedback,
                  DateTime.now(),
                )) ...[
                  const SizedBox(height: 16),
                  FeedbackCard(controller: controller),
                ],
                if (stampRestaurantId != null)
                  if (s.stampCards[stampRestaurantId]
                      case final card?) ...[
                    const SizedBox(height: 16),
                    _StampSection(card: card, controller: controller),
                  ],
                const SizedBox(height: 16),
                _TableButton(hasTable: s.activeTable != null),
                const SizedBox(height: 20),
                _RecentActivity(items: s.recentActivity),
              ],
            ),
          ),
        );
      },
    );
  }
}

void _showZoomedQr(
  BuildContext context,
  String value,
  String label, {
  String? restaurantId,
  String? badgeOverride,
}) {
  final colors = context.colorScheme;
  final shortCode = BocadooQrParser.toShortCode(value, restaurantId: restaurantId);
  final qrData = AppMode.useMock ? shortCode : value;
  if (!AppMode.useMock && qrData.isEmpty) return;
  final displayCode = badgeOverride ?? shortCode;
  showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Cerrar QR ampliado',
    pageBuilder: (ctx, _, _) => GestureDetector(
      onTap: () => Navigator.of(ctx).pop(),
      child: Material(
        color: colors.surface,
        child: SafeArea(
          child: Stack(
            children: [
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label.toUpperCase(),
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.8,
                        color: colors.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: ctx.bocadooColors.qrBackground,
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: colors.outlineVariant),
                      ),
                      child: _Qr(value: qrData, size: 280),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: colors.primaryContainer,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        displayCode,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 2.5,
                          color: colors.primary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Toca en cualquier lugar para cerrar',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Positioned(
                top: 8,
                right: 8,
                child: IconButton.filledTonal(
                  tooltip: 'Cerrar QR ampliado',
                  onPressed: () => Navigator.of(ctx).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _WalletTopBar extends StatelessWidget {
  final CustomerUiState state;

  const _WalletTopBar({required this.state});

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            gradient: b.heroGradient,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(
            Icons.wallet_rounded,
            size: 20,
            color: b.imageForeground,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Tu billetera Bocadoo',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: colors.onSurfaceVariant,
                ),
              ),
              Text(
                'Mi Pase',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  height: 1.1,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
        ),
        if (state.isOffline)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(AppTheme.buttonRadius),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.wifi_off_rounded, size: 14, color: colors.primary),
                const SizedBox(width: 4),
                Text(
                  'Offline',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: colors.primary,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _ConsumptionConfirmedBanner extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;

  const _ConsumptionConfirmedBanner({
    required this.message,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final b = context.bocadooColors;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: b.successContainer,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: b.success.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.check_circle_rounded, size: 20, color: b.success),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: b.onSuccessContainer,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Cerrar aviso',
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: Icon(Icons.close_rounded, size: 18, color: b.onSuccessContainer),
          ),
        ],
      ),
    );
  }
}

class _WalletCardData {
  const _WalletCardData({
    required this.keyId,
    required this.chipLabel,
    required this.chipIcon,
    required this.title,
    required this.orderType,
    this.totalCents,
    this.availableLunches,
    this.scheduledTime,
    this.countdownLabel,
    this.isConfirmedOnTheWay = false,
    this.onConfirmOnTheWay,
    this.extraCashCents = 0,
    this.qrData = '',
    this.hasActiveOrderQr = false,
    this.inactiveQrLabel = 'Genera un pedido para obtener tu QR',
    this.statusBadgeLabel,
    this.statusBadgeIcon,
    this.metricLabelOverride,
    this.metricValueOverride,
    this.extraPillLabelOverride,
    this.expiryLine,
    this.dormantQrIcon,
    this.actionLabel = 'VER ESTADO',
    this.shortRestaurantId,
    this.displayCodeOverride,
    required this.onViewStatus,
    this.onTapInactiveQr,
    this.contextualFooter,
  });

  final String keyId;
  final String chipLabel;
  final IconData chipIcon;
  final String title;
  final BocadooOrderCardType orderType;
  final int? totalCents;
  final int? availableLunches;
  final String? scheduledTime;
  final String? countdownLabel;
  final bool isConfirmedOnTheWay;
  final VoidCallback? onConfirmOnTheWay;
  final int extraCashCents;
  final String qrData;
  final bool hasActiveOrderQr;
  final String inactiveQrLabel;
  final String? statusBadgeLabel;
  final IconData? statusBadgeIcon;
  final String? metricLabelOverride;
  final String? metricValueOverride;
  final String? extraPillLabelOverride;
  final String? expiryLine;
  final IconData? dormantQrIcon;
  final String actionLabel;
  final String? shortRestaurantId;
  final String? displayCodeOverride;
  final VoidCallback onViewStatus;
  final VoidCallback? onTapInactiveQr;
  final Widget? contextualFooter;
}

class _WalletDeck extends StatelessWidget {
  final CustomerUiState state;
  final CustomerController controller;
  final List<CustomerPass> activePasses;
  final bool showYellowDiscover;

  const _WalletDeck({
    required this.state,
    required this.controller,
    required this.activePasses,
    required this.showYellowDiscover,
  });

  static String? _formatCountdown(
    DateTime? deadlineUtc, {
    String prefix = 'Llega en',
  }) {
    if (deadlineUtc == null) return null;
    final left = deadlineUtc.toUtc().difference(DateTime.now().toUtc());
    if (left.isNegative || left.inSeconds <= 0) return null;
    final hours = left.inHours;
    final mins = (left.inMinutes % 60).toString().padLeft(2, '0');
    final secs = (left.inSeconds % 60).toString().padLeft(2, '0');
    return hours > 0 ? '$prefix $hours:$mins:$secs' : '$prefix $mins:$secs';
  }

  static bool _orderMatchesPass(ActiveOrder order, CustomerPass pass) {
    final oId = (order.restaurantId ?? '').trim().toLowerCase();
    final pId = pass.restaurantId.trim().toLowerCase();
    if (oId.isNotEmpty && pId.isNotEmpty && oId == pId) return true;
    final oName = order.restaurantName.trim().toLowerCase();
    final pName = pass.restaurantName.trim().toLowerCase();
    if (oName.isNotEmpty && pName.isNotEmpty && oName == pName) return true;
    return false;
  }

  static List<CustomerPass> _consolidatePassesByRestaurant(
    List<CustomerPass> raw,
  ) {
    if (raw.length <= 1) return raw;
    final byGroup = <String, List<CustomerPass>>{};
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
      byGroup.putIfAbsent(key, () => <CustomerPass>[]).add(p);
    }
    final consolidated = <CustomerPass>[];
    for (final list in byGroup.values) {
      if (list.length == 1) {
        consolidated.add(list.first);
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
      final first = source.first;
      consolidated.add(
        CustomerPass(
          id: first.id,
          userId: first.userId,
          studentName: first.studentName,
          studentCareer: first.studentCareer,
          planName: 'Plan consolidado (${source.length})',
          totalLunches: sumTot >= sumRem ? sumTot : sumRem,
          remainingLunches: sumRem,
          expiresAt: earliest,
          status: first.status,
          restaurantId: resolvedRestId,
          restaurantName: first.restaurantName,
          avatarUrl: avatarUrl,
          qrToken: qrToken,
        ),
      );
    }
    return consolidated;
  }

  List<_WalletCardData> _buildCards(BuildContext context) {
    final cards = <_WalletCardData>[];
    final order = state.activeOrder;
    final table = state.activeTable;
    final rawFrontPasses = activePasses.isNotEmpty
        ? activePasses
        : state.passes
            .where((p) => p.remainingLunches > 0 && !p.isExpired)
            .toList();
    final frontPasses = _consolidatePassesByRestaurant(rawFrontPasses);

    // Detecta si la orden activa pertenece a un Plan Activo del mismo restaurante:
    // en ese caso se integra DENTRO de la tarjeta morada del Plan (sin duplicar tarjeta).
    final activeOrder =
        (order != null && !order.isDelivered && !order.estaExpiradoLocalmente)
            ? order
            : null;
    final isOrderFlash =
        activeOrder != null && controller.isFlashOfferOrder(activeOrder);
    final isOrderSoloCarta = activeOrder != null && activeOrder.esSoloCarta;
    final isOrderPlanType = activeOrder != null &&
        !isOrderFlash &&
        !isOrderSoloCarta &&
        activeOrder.usaPlan;
    final matchedPlanForActiveOrder = isOrderPlanType
        ? frontPasses
            .where((p) => _orderMatchesPass(activeOrder, p))
            .firstOrNull
        : null;

    // 1. Preorden activa independiente (Solo Carta, Preorden sin plan u Oferta Flash).
    // Si usa un Plan Activo existente, se renderiza integrada en la tarjeta del Plan.
    if (activeOrder != null && matchedPlanForActiveOrder == null) {
      final isFlash = isOrderFlash;
      final isSoloCarta = isOrderSoloCarta;
      final effectiveHasPlan = isOrderPlanType;
      final cashToPayCents = activeOrder.montoAPagarCentavos;
      final orderType = isFlash
          ? BocadooOrderCardType.flashOffer
          : (isSoloCarta
              ? BocadooOrderCardType.soloCarta
              : (effectiveHasPlan
                  ? BocadooOrderCardType.preorderWithPlan
                  : BocadooOrderCardType.preorderWithoutPlan));
      final arrivalUtc = controller.effectiveArrivalUtcFor(activeOrder);
      final isBeforeArrival =
          arrivalUtc != null && arrivalUtc.isAfter(DateTime.now().toUtc());
      final orderDeadlineUtc = controller.effectiveDeadlineUtcFor(activeOrder);
      final orderKey = 'order:${activeOrder.orderNumber}';
      final isConfirmed = state.confirmedOrderKeys.contains(orderKey);
      final shortCode = BocadooQrParser.toShortCode(
        activeOrder.qrPayload,
        restaurantId: activeOrder.restaurantId,
      );
      final qrData = AppMode.useMock ? shortCode : activeOrder.qrPayload;
      final orderMenuAvail = activeOrder.restaurantId != null
          ? state.menuAvailabilityFor(activeOrder.restaurantId!)
          : MenuAvailabilityState.disponible;
      final isOrderMenuPublished =
          isSoloCarta || orderMenuAvail != MenuAvailabilityState.sinPublicar;
      final hasQr = qrData.isNotEmpty && isOrderMenuPublished;
      final chipLabel = isFlash
          ? 'Flash · ${activeOrder.restaurantName}'
          : (isSoloCarta
              ? 'Orden a la Carta #${activeOrder.orderNumber} · Por Cobrar'
              : (effectiveHasPlan
                  ? 'Orden c/Plan #${activeOrder.orderNumber}'
                  : 'Preorden #${activeOrder.orderNumber}'));
      final chipIcon = isFlash
          ? Icons.bolt_rounded
          : (isSoloCarta
              ? Icons.restaurant_menu_rounded
              : (effectiveHasPlan
                  ? Icons.confirmation_number_rounded
                  : Icons.receipt_long_rounded));
      final arrivalText = (activeOrder.estimatedArrivalLabel ?? '').trim();
      final limitText = activeOrder.venceEn != null
          ? 'Límite ${EcuadorTime.formatHhmm(activeOrder.venceEn!)}'
          : '';
      final compactScheduleLine = [
        if (arrivalText.isNotEmpty) 'Llega $arrivalText',
        if (limitText.isNotEmpty) limitText,
      ].join(' · ');
      final countdownText = _formatCountdown(
        orderDeadlineUtc,
        prefix: (!isFlash && isBeforeArrival) ? 'Llega en' : 'Vence en',
      );

      cards.add(
        _WalletCardData(
          keyId: 'order:${activeOrder.orderNumber}',
          chipLabel: chipLabel,
          chipIcon: chipIcon,
          title: activeOrder.restaurantName,
          orderType: orderType,
          totalCents: effectiveHasPlan ? null : cashToPayCents,
          availableLunches:
              effectiveHasPlan ? activeOrder.planCreditsUsed : null,
          scheduledTime: isSoloCarta || countdownText != null
              ? null
              : (arrivalText.isNotEmpty ? arrivalText : null),
          countdownLabel: countdownText,
          expiryLine: compactScheduleLine.isNotEmpty
              ? compactScheduleLine
              : null,
          isConfirmedOnTheWay: isSoloCarta ? false : isConfirmed,
          onConfirmOnTheWay: (isSoloCarta || isConfirmed)
              ? null
              : () => controller.confirmOrderOnTheWay(orderKey),
          extraCashCents: effectiveHasPlan ? cashToPayCents : 0,
          extraPillLabelOverride: isSoloCarta
              ? null
              : (effectiveHasPlan && cashToPayCents > 0
                  ? 'Saldo caja: ${formatCents(cashToPayCents)}'
                  : null),
          qrData: qrData,
          hasActiveOrderQr: hasQr,
          inactiveQrLabel:
              !isOrderMenuPublished ? 'Menú sin publicar' : 'Generando QR...',
          statusBadgeLabel: isSoloCarta
              ? 'Solo Carta'
              : (effectiveHasPlan ? 'Pedido Activo' : null),
          statusBadgeIcon: isSoloCarta
              ? Icons.restaurant_menu_rounded
              : (effectiveHasPlan ? Icons.confirmation_number_rounded : null),
          actionLabel: 'VER ESTADO',
          shortRestaurantId: activeOrder.restaurantId,
          displayCodeOverride:
              !AppMode.useMock ? '#${activeOrder.orderNumber}' : null,
          onViewStatus: () =>
              context.push('/customer/pedido/${activeOrder.orderNumber}'),
        ),
      );
    }

    // 2. Orden grupal activa (solo si el restaurante ya publicó el menú de hoy)
    if (table != null) {
      final simSession = GroupOrderSimulationStore.instance.sessionById(table.id) ??
          GroupOrderSimulationStore.instance.activeSession;
      final tableRestId = simSession?.restaurantId ??
          state.restaurants
              .where(
                (r) =>
                    r.name.trim().toLowerCase() ==
                    table.restaurantName.trim().toLowerCase(),
              )
              .firstOrNull
              ?.id;
      final tableMenuAvail = tableRestId != null
          ? state.menuAvailabilityFor(tableRestId)
          : MenuAvailabilityState.disponible;
      final isTableMenuPublished =
          tableMenuAvail != MenuAvailabilityState.sinPublicar;

      if (!isTableMenuPublished) {
        unawaited(controller.cancelSharedTable(table.id));
      } else {
        final isMesaCollecting = simSession != null &&
            simSession.status == GroupOrderStatus.collecting;
        final isMesaConfirmed = simSession != null &&
            simSession.status == GroupOrderStatus.confirmed;
        final shortCode = BocadooQrParser.toShortCode(table.url);
        final qrData = isMesaConfirmed
            ? simSession.qrPayload
            : (AppMode.useMock ? shortCode : table.url);
        final title = table.restaurantName;

        final tableTimeStr = simSession?.timeHhmm ?? table.time;
        DateTime? tableDeadlineUtc;
        if (RegExp(r'^\d{1,2}:\d{2}$').hasMatch(tableTimeStr.trim())) {
          try {
            tableDeadlineUtc = EcuadorTime.todayAtUtc(tableTimeStr.trim());
          } catch (_) {}
        }
        final tableKey = 'table:${table.id}';
        final tableConfirmed = state.confirmedOrderKeys.contains(tableKey);
        final isTableExpired = !tableConfirmed &&
            !isMesaCollecting &&
            tableDeadlineUtc != null &&
            DateTime.now().toUtc().isAfter(tableDeadlineUtc);

        cards.add(
          _WalletCardData(
            keyId: tableKey,
            chipLabel: 'Pedido Grupal',
            chipIcon: Icons.groups_rounded,
            title: title,
            orderType: BocadooOrderCardType.groupOrder,
            totalCents: controller.tableTotalCentsFor(table, state),
            scheduledTime: tableTimeStr,
            countdownLabel: isTableExpired
                ? null
                : _formatCountdown(tableDeadlineUtc, prefix: 'Llega en'),
            isConfirmedOnTheWay: tableConfirmed,
            onConfirmOnTheWay: (tableConfirmed || isTableExpired)
                ? null
                : () => controller.confirmOrderOnTheWay(tableKey),
            qrData: qrData,
            hasActiveOrderQr: isTableMenuPublished &&
                !isMesaCollecting &&
                !isTableExpired &&
                qrData.isNotEmpty,
            statusBadgeLabel: 'Pedido Grupal',
            statusBadgeIcon: Icons.groups_rounded,
            inactiveQrLabel: isTableExpired
                ? 'Orden Expirada / Cancelada'
                : (isMesaCollecting
                      ? 'Esperando (${simSession.confirmedCount}/${simSession.totalParticipants})'
                      : 'QR pendiente'),
            actionLabel: 'VER ESTADO',
            displayCodeOverride:
                isMesaConfirmed ? 'Mesa #${simSession.shortCode}' : null,
            onViewStatus: () => context.push(
              '/customer/mesa?groupOrderId=${table.id}${simSession != null ? '&restaurantId=${simSession.restaurantId}' : ''}',
            ),
            contextualFooter: isMesaCollecting
                ? _PendingGroupTableBlock(
                    confirmedCount: simSession.confirmedCount,
                    totalCount: simSession.totalParticipants,
                    restaurantName: simSession.restaurantName,
                    onOpenMesa: () => context.push(
                      '/customer/mesa?groupOrderId=${table.id}&restaurantId=${simSession.restaurantId}',
                    ),
                    onCancelMesa: () =>
                        _confirmCancelGroupTable(context, controller, table.id),
                  )
                : null,
          ),
        );
      }
    }

    // 3. Planes activos (Tarjeta morada única por restaurante; si hay un pedido
    // activo cubierto por el Plan en ese local, se integra en esta misma tarjeta).
    for (final pass in frontPasses) {
      // Cruza el plan activo con el listado vivo de restaurantes (por ID o nombre
      // normalizado) para reflejar de inmediato si el menú de hoy ya está publicado.
      final passRestKey = pass.restaurantId.trim();
      final passNameKey = pass.restaurantName.trim().toLowerCase();
      Restaurant? matchedRest;
      for (final r in state.restaurants) {
        if (passRestKey.isNotEmpty && r.id.trim() == passRestKey) {
          matchedRest = r;
          break;
        }
      }
      if (matchedRest == null && passNameKey.isNotEmpty) {
        for (final r in state.restaurants) {
          if (r.name.trim().toLowerCase() == passNameKey) {
            matchedRest = r;
            break;
          }
        }
      }
      final resolvedRestId =
          (matchedRest != null && matchedRest.id.trim().isNotEmpty)
              ? matchedRest.id
              : pass.restaurantId;

      final integratedOrder = (activeOrder != null &&
              isOrderPlanType &&
              _orderMatchesPass(activeOrder, pass))
          ? activeOrder
          : null;
      if (integratedOrder != null) {
        final arrivalUtc = controller.effectiveArrivalUtcFor(integratedOrder);
        final isBeforeArrival =
            arrivalUtc != null && arrivalUtc.isAfter(DateTime.now().toUtc());
        final orderDeadlineUtc =
            controller.effectiveDeadlineUtcFor(integratedOrder);
        final orderKey = 'order:${integratedOrder.orderNumber}';
        final isConfirmed = state.confirmedOrderKeys.contains(orderKey);
        final shortCode = BocadooQrParser.toShortCode(
          integratedOrder.qrPayload,
          restaurantId: integratedOrder.restaurantId ?? resolvedRestId,
        );
        final qrData =
            AppMode.useMock ? shortCode : integratedOrder.qrPayload;
        final arrivalText = (integratedOrder.estimatedArrivalLabel ?? '').trim();
        final cashToPayCents = integratedOrder.montoAPagarCentavos;
        final footerLine = [
          '${pass.remainingLunches} disponibles',
          if (arrivalText.isNotEmpty) 'Llega $arrivalText',
          if (cashToPayCents > 0) '+${formatCents(cashToPayCents)} caja',
        ].join(' · ');

        cards.insert(
          0,
          _WalletCardData(
            keyId:
                'pass:${resolvedRestId.trim().isNotEmpty ? resolvedRestId.trim().toLowerCase() : passNameKey}',
            chipLabel: 'Pedido c/Plan · ${matchedRest?.name ?? pass.restaurantName}',
            chipIcon: Icons.confirmation_number_rounded,
            title: matchedRest?.name ?? pass.restaurantName,
            orderType: BocadooOrderCardType.preorderWithPlan,
            availableLunches: pass.remainingLunches,
            countdownLabel: _formatCountdown(
              orderDeadlineUtc,
              prefix: isBeforeArrival ? 'Llega en' : 'Vence en',
            ),
            isConfirmedOnTheWay: isConfirmed,
            onConfirmOnTheWay: isConfirmed
                ? null
                : () => controller.confirmOrderOnTheWay(orderKey),
            expiryLine: footerLine,
            qrData: qrData,
            hasActiveOrderQr: qrData.isNotEmpty,
            inactiveQrLabel: 'Generando QR...',
            statusBadgeLabel: 'Pedido Activo',
            statusBadgeIcon: Icons.confirmation_number_rounded,
            actionLabel: 'VER ESTADO',
            shortRestaurantId: resolvedRestId,
            displayCodeOverride:
                !AppMode.useMock ? '#${integratedOrder.orderNumber}' : null,
            onViewStatus: () =>
                context.push('/customer/pedido/${integratedOrder.orderNumber}'),
          ),
        );
        continue;
      }

      MenuAvailabilityState menuAvail = state.menuAvailabilityFor(resolvedRestId);
      if (matchedRest != null && matchedRest.isMenuSoldOutToday) {
        menuAvail = MenuAvailabilityState.agotadoTotal;
      } else if ((matchedRest != null && matchedRest.todayMenu.isNotEmpty) ||
          state.todayMenuPublishedByRest[resolvedRestId] == true ||
          state.todayMenuPublishedByRest[pass.restaurantId] == true ||
          state.menuAvailabilityFor(pass.restaurantId) ==
              MenuAvailabilityState.disponible) {
        menuAvail = MenuAvailabilityState.disponible;
      }

      final passQr = (pass.qrToken != null && pass.qrToken!.isNotEmpty)
          ? pass.qrToken!
          : (AppMode.useMock
              ? BocadooQrParser.generateQrPayload(
                  pass.userId,
                  null,
                  resolvedRestId,
                )
              : '');
      final hasPassQr = passQr.isNotEmpty &&
          pass.remainingLunches > 0 &&
          !pass.isExpired &&
          menuAvail == MenuAvailabilityState.disponible;
      final inactiveLabel = switch (menuAvail) {
        MenuAvailabilityState.sinPublicar => 'Menú sin publicar',
        MenuAvailabilityState.agotadoTotal => 'Menú agotado hoy',
        MenuAvailabilityState.disponible => 'Genera un pedido para obtener tu QR',
      };
      void openRest() => context.push('/customer/restaurants/$resolvedRestId');
      final availablePillLabel = '${pass.remainingLunches} disponibles';
      final expiryDateLabel =
          'Vence: ${pass.expiresAt.day.toString().padLeft(2, '0')}/${pass.expiresAt.month.toString().padLeft(2, '0')}/${pass.expiresAt.year}';

      cards.add(
        _WalletCardData(
          keyId: 'pass:${resolvedRestId.trim().isNotEmpty ? resolvedRestId.trim().toLowerCase() : passNameKey}',
          chipLabel: 'Pase de Almuerzo · ${pass.restaurantName}',
          chipIcon: Icons.confirmation_number_rounded,
          title: matchedRest?.name ?? pass.restaurantName,
          orderType: BocadooOrderCardType.preorderWithPlan,
          availableLunches: pass.remainingLunches,
          extraPillLabelOverride: availablePillLabel,
          expiryLine: expiryDateLabel,
          qrData: passQr,
          hasActiveOrderQr: hasPassQr,
          inactiveQrLabel: inactiveLabel,
          statusBadgeLabel: 'Plan Activo',
          actionLabel: 'PEDIR HOY',
          shortRestaurantId: resolvedRestId,
          onViewStatus: openRest,
          onTapInactiveQr: openRest,
          contextualFooter: switch (menuAvail) {
            MenuAvailabilityState.sinPublicar => _MenuNotPublishedQrBlock(
                restaurantId: resolvedRestId,
                onRefresh: () => controller.loadDashboard(silent: true),
              ),
            MenuAvailabilityState.agotadoTotal => _MenuSoldOutQrBlock(
                restaurantId: resolvedRestId,
                hasReservedOrder: false,
                onOpenOrderQr: null,
                onRefresh: () => controller.loadDashboard(silent: true),
              ),
            MenuAvailabilityState.disponible => null,
          },
        ),
      );
    }

    // 4. Tarjetas temporales de solicitud de plan ("Pendiente de aprobación")
    for (final pending in state.pendingPlanRequests) {
      final pendingName = pending.restaurant.name.trim().toLowerCase();
      final hasActiveHere = frontPasses.any(
        (p) =>
            p.restaurantId == pending.plan.restaurantId ||
            (pendingName.isNotEmpty &&
                p.restaurantName.trim().toLowerCase() == pendingName),
      );
      if (hasActiveHere) continue;

      cards.add(
        _WalletCardData(
          keyId: 'pending:${pending.plan.restaurantId}',
          chipLabel: 'Pendiente · ${pending.restaurant.name}',
          chipIcon: Icons.hourglass_top_rounded,
          title: pending.restaurant.name,
          orderType: BocadooOrderCardType.preorderWithPlan,
          availableLunches: pending.plan.lunches,
          metricLabelOverride: 'Plan solicitado',
          metricValueOverride: '${pending.plan.lunches} almuerzos',
          extraPillLabelOverride: '${formatCents(pending.plan.priceCents)} en caja',
          hasActiveOrderQr: false,
          inactiveQrLabel: 'Esperando aprobación en caja',
          dormantQrIcon: Icons.hourglass_top_rounded,
          statusBadgeLabel: 'Pendiente de aprobación',
          statusBadgeIcon: Icons.hourglass_top_rounded,
          actionLabel: 'VER ESTADO',
          shortRestaurantId: pending.restaurant.id,
          onViewStatus: () =>
              _showPendingPlanStatusSheet(context, controller, pending),
          onTapInactiveQr: () =>
              _showPendingPlanStatusSheet(context, controller, pending),
        ),
      );
    }

    return cards;
  }

  Future<void> _showPendingPlanStatusSheet(
    BuildContext context,
    CustomerController controller,
    PendingPlanRequest pending,
  ) async {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    final textTheme = Theme.of(context).textTheme;
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      backgroundColor: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: b.walletAccent.withValues(alpha: 0.28),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.hourglass_top_rounded,
                      color: b.onWalletAccent,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Solicitud pendiente de aprobación',
                          style: (textTheme.titleMedium ?? const TextStyle())
                              .copyWith(
                            fontWeight: FontWeight.w900,
                            color: colors.onSurface,
                          ),
                        ),
                        Text(
                          pending.restaurant.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: (textTheme.bodySmall ?? const TextStyle())
                              .copyWith(
                            fontWeight: FontWeight.w700,
                            color: colors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: colors.primaryContainer.withValues(alpha: 0.36),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${pending.plan.name} · ${pending.plan.lunches} almuerzos',
                      style: (textTheme.titleSmall ?? const TextStyle())
                          .copyWith(
                        fontWeight: FontWeight.w800,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Monto a cancelar en caja: ${formatCents(pending.plan.priceCents)}',
                      style: (textTheme.bodyMedium ?? const TextStyle())
                          .copyWith(
                        fontWeight: FontWeight.w800,
                        color: colors.primary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Tu solicitud ya fue enviada al dueño del restaurante. Cuando realices el pago en caja y la aprueben, esta tarjeta se convertirá automáticamente en tu Plan Activo.',
                      style: (textTheme.bodySmall ?? const TextStyle())
                          .copyWith(
                        height: 1.4,
                        fontWeight: FontWeight.w500,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  controller.refreshLive();
                },
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Actualizar estado'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () async {
                  Navigator.of(ctx).pop();
                  await controller
                      .dismissPendingPlanRequest(pending.plan.restaurantId);
                },
                icon: Icon(Icons.close_rounded, size: 18, color: colors.error),
                label: Text(
                  'Cancelar solicitud',
                  style: TextStyle(color: colors.error),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmCancelGroupTable(
    BuildContext context,
    CustomerController controller,
    String tableId,
  ) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('¿Cancelar pedido grupal?'),
        content: const Text(
          'Se cerrará esta mesa compartida sin costo alguno y tus amigos ya no podrán unirse.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Seguir en la mesa'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              'Cancelar pedido',
              style: TextStyle(color: ctx.colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (confirm != true || !context.mounted) return;
    final ok = await controller.cancelSharedTable(tableId);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          ok
              ? 'Pedido grupal cancelado'
              : (controller.lastActionError ??
                  'No se pudo cancelar el pedido grupal'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cards = _buildCards(context);
    final hasAnyCard = cards.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showYellowDiscover)
          Align(
            alignment: Alignment.topCenter,
            heightFactor: hasAnyCard ? 0.78 : 1.0,
            child: _DiscoverWalletTab(
              onTap: () => context.go('/customer/restaurants'),
            ),
          ),
        if (hasAnyCard)
          _WalletCardStack(
            cards: cards,
            focusedCardKey: state.focusedWalletCardKey,
            focusTick: state.walletFocusTick,
          )
        else
          const _EmptyPlanPrompt(),
      ],
    );
  }
}

/// Mazo interactivo tipo Apple Wallet con apilamiento vertical escalonado,
/// toque directo en pestañas traseras y swipe horizontal cíclico sin conflicto con scroll vertical.
class _WalletCardStack extends StatefulWidget {
  const _WalletCardStack({
    required this.cards,
    required this.focusedCardKey,
    required this.focusTick,
  });

  final List<_WalletCardData> cards;
  final String? focusedCardKey;
  final int focusTick;

  @override
  State<_WalletCardStack> createState() => _WalletCardStackState();
}

class _WalletCardStackState extends State<_WalletCardStack>
    with SingleTickerProviderStateMixin {
  static const double _peekOffset = 46.0;
  static const double _cardHeight = 246.0;
  static const int _maxVisibleLayers = 4;

  late final AnimationController _swipeAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  Animation<double>? _offsetTween;

  List<String> _orderedKeys = [];
  int _lastHandledTick = -1;
  double _dragOffsetX = 0.0;
  bool _pendingRotate = false;

  @override
  void initState() {
    super.initState();
    _swipeAnim.addListener(() {
      if (!mounted || _offsetTween == null) return;
      setState(() => _dragOffsetX = _offsetTween!.value);
    });
    _swipeAnim.addStatusListener((status) {
      if (status == AnimationStatus.completed && _pendingRotate) {
        _pendingRotate = false;
        if (mounted) {
          setState(() {
            if (_orderedKeys.length > 1) {
              final first = _orderedKeys.removeAt(0);
              _orderedKeys.add(first);
            }
            _dragOffsetX = 0.0;
          });
        }
      }
    });
    _syncOrder(initial: true);
  }

  @override
  void didUpdateWidget(covariant _WalletCardStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncOrder(initial: false);
  }

  @override
  void dispose() {
    _swipeAnim.dispose();
    super.dispose();
  }

  void _syncOrder({required bool initial}) {
    final incomingKeys = [for (final c in widget.cards) c.keyId];
    final next = [for (final k in _orderedKeys) if (incomingKeys.contains(k)) k];
    for (final k in incomingKeys) {
      if (!next.contains(k)) {
        if (k == widget.focusedCardKey) {
          next.insert(0, k);
        } else {
          next.add(k);
        }
      }
    }

    if (widget.focusTick != _lastHandledTick || initial) {
      _lastHandledTick = widget.focusTick;
      final fk = widget.focusedCardKey;
      if (fk != null && next.contains(fk)) {
        next.remove(fk);
        next.insert(0, fk);
      }
    }

    _orderedKeys = next;
  }

  void _bringToFront(String keyId) {
    if (_orderedKeys.isEmpty || _orderedKeys.first == keyId) return;
    _swipeAnim.stop();
    _pendingRotate = false;
    setState(() {
      _dragOffsetX = 0.0;
      _orderedKeys.remove(keyId);
      _orderedKeys.insert(0, keyId);
    });
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details) {
    if (_orderedKeys.length < 2 || _pendingRotate) return;
    setState(() {
      _dragOffsetX = (_dragOffsetX + details.delta.dx).clamp(-260.0, 260.0);
    });
  }

  void _onHorizontalDragEnd(DragEndDetails details) {
    if (_orderedKeys.length < 2 || _pendingRotate) return;
    final vx = details.velocity.pixelsPerSecond.dx;
    final shouldRotate = _dragOffsetX.abs() > 72 || vx.abs() > 420;
    if (shouldRotate) {
      final dir = _dragOffsetX == 0 ? (vx >= 0 ? 1.0 : -1.0) : _dragOffsetX.sign;
      final width = MediaQuery.sizeOf(context).width;
      _pendingRotate = true;
      _offsetTween = Tween<double>(
        begin: _dragOffsetX,
        end: dir * width,
      ).animate(
        CurvedAnimation(parent: _swipeAnim, curve: Curves.easeOutCubic),
      );
      _swipeAnim.forward(from: 0);
    } else {
      _pendingRotate = false;
      _offsetTween = Tween<double>(
        begin: _dragOffsetX,
        end: 0.0,
      ).animate(
        CurvedAnimation(parent: _swipeAnim, curve: Curves.easeOutCubic),
      );
      _swipeAnim.forward(from: 0);
    }
  }

  void _onHorizontalDragCancel() {
    if (_pendingRotate || _dragOffsetX == 0) return;
    _offsetTween = Tween<double>(
      begin: _dragOffsetX,
      end: 0.0,
    ).animate(
      CurvedAnimation(parent: _swipeAnim, curve: Curves.easeOutCubic),
    );
    _swipeAnim.forward(from: 0);
  }

  List<Color> _gradientForCard(
    BocadooOrderCardType type,
    int depth,
    BocadooColors b,
  ) {
    final base = switch (type) {
      BocadooOrderCardType.preorderWithPlan => b.cardPlanGradient,
      BocadooOrderCardType.preorderWithoutPlan => b.cardPreorderGradient,
      BocadooOrderCardType.groupOrder => b.cardGroupGradient,
      BocadooOrderCardType.soloCarta => b.cardSoloCartaGradient,
      BocadooOrderCardType.flashOffer => b.cardFlashGradient,
    };
    if (depth == 0) return base;
    final factor = (0.14 * depth).clamp(0.0, 0.36);
    return [
      Color.lerp(base[0], Colors.black, factor) ?? base[0],
      Color.lerp(base[1], Colors.black, factor) ?? base[1],
    ];
  }

  List<BoxShadow> _shadowForCard(
    Color accent,
    int depth,
    ColorScheme colors,
  ) => [
        BoxShadow(
          color: colors.shadow.withValues(alpha: depth == 0 ? 0.24 : 0.14),
          blurRadius: depth == 0 ? 22 : 10,
          offset: Offset(0, depth == 0 ? -4 : -2),
        ),
        if (depth == 0)
          BoxShadow(
            color: accent.withValues(alpha: 0.24),
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
      ];

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    final byKey = {for (final c in widget.cards) c.keyId: c};
    final orderedCards = [
      for (final k in _orderedKeys)
        if (byKey[k] != null) byKey[k]!,
    ];
    if (orderedCards.isEmpty) return const SizedBox.shrink();

    final frontCard = orderedCards.first;
    final visibleCount = orderedCards.length.clamp(1, _maxVisibleLayers);
    final stackHeight = _cardHeight + (visibleCount - 1) * _peekOffset;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: stackHeight,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Pintamos desde la capa más trasera (depth = visibleCount - 1) hasta el frente (depth = 0).
              for (var depth = visibleCount - 1; depth >= 0; depth--)
                () {
                  final card = orderedCards[depth];
                  final topOffset = (visibleCount - 1 - depth) * _peekOffset;
                  final scale = (1.0 - depth * 0.025).clamp(0.90, 1.0);
                  final isFront = depth == 0;

                  Widget cardWidget = SizedBox(
                    height: _cardHeight,
                    child: BocadooOrderCard(
                      restaurantName: card.title,
                      orderType: card.orderType,
                      totalCents: card.totalCents,
                      availableLunches: card.availableLunches,
                      scheduledTime: card.scheduledTime,
                      countdownLabel: card.countdownLabel,
                      isConfirmedOnTheWay: card.isConfirmedOnTheWay,
                      onConfirmOnTheWay: isFront ? card.onConfirmOnTheWay : null,
                      extraCashCents: card.extraCashCents,
                      qrPayload: card.qrData,
                      hasActiveOrderQr: card.hasActiveOrderQr,
                      inactiveQrLabel: card.inactiveQrLabel,
                      statusBadgeLabel: card.statusBadgeLabel,
                      statusBadgeIcon: card.statusBadgeIcon,
                      metricLabelOverride: card.metricLabelOverride,
                      metricValueOverride: card.metricValueOverride,
                      extraPillLabelOverride: card.extraPillLabelOverride,
                      expiryLine: card.expiryLine,
                      dormantQrIcon: card.dormantQrIcon,
                      actionLabel: card.actionLabel,
                      gradientColors: _gradientForCard(card.orderType, depth, b),
                      boxShadow: _shadowForCard(
                        _gradientForCard(card.orderType, depth, b).last,
                        depth,
                        colors,
                      ),
                      onTapQr: isFront && card.hasActiveOrderQr
                          ? () => _showZoomedQr(
                                context,
                                card.qrData,
                                card.title,
                                restaurantId: card.shortRestaurantId,
                                badgeOverride: card.displayCodeOverride,
                              )
                          : null,
                      onTapInactiveQr: isFront ? card.onTapInactiveQr : null,
                      onTapViewStatus:
                          isFront ? card.onViewStatus : () => _bringToFront(card.keyId),
                    ),
                  );

                  if (isFront) {
                    final screenW = MediaQuery.sizeOf(context).width;
                    final opacity =
                        (1.0 - (_dragOffsetX.abs() / screenW) * 0.45).clamp(0.55, 1.0);
                    cardWidget = GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragUpdate: _onHorizontalDragUpdate,
                      onHorizontalDragEnd: _onHorizontalDragEnd,
                      onHorizontalDragCancel: _onHorizontalDragCancel,
                      child: Transform.translate(
                        offset: Offset(_dragOffsetX, 0),
                        child: Transform.rotate(
                          angle: _dragOffsetX * 0.0005,
                          child: Opacity(opacity: opacity, child: cardWidget),
                        ),
                      ),
                    );
                  } else {
                    cardWidget = GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _bringToFront(card.keyId),
                      child: AbsorbPointer(child: cardWidget),
                    );
                  }

                  return AnimatedPositioned(
                    key: ValueKey('wallet_layer_${card.keyId}'),
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeOutCubic,
                    top: topOffset,
                    left: 0,
                    right: 0,
                    child: AnimatedScale(
                      scale: scale,
                      alignment: Alignment.topCenter,
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      child: cardWidget,
                    ),
                  );
                }(),
            ],
          ),
        ),
        if (widget.cards.length >= 2) ...[
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final card in widget.cards)
                GestureDetector(
                  onTap: () => _bringToFront(card.keyId),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    width: card.keyId == frontCard.keyId ? 24 : 10,
                    height: 5,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(
                      color: card.keyId == frontCard.keyId
                          ? colors.primary
                          : colors.outlineVariant,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (frontCard.contextualFooter != null) ...[
          const SizedBox(height: 12),
          frontCard.contextualFooter!,
        ],
      ],
    );
  }
}

class _DiscoverWalletTab extends StatelessWidget {
  final VoidCallback onTap;

  const _DiscoverWalletTab({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final b = context.bocadooColors;
    return Material(
      color: b.walletAccent,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      elevation: 2,
      child: InkWell(
        onTap: onTap,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
          child: Row(
            children: [
              Icon(Icons.explore_rounded, size: 22, color: b.onWalletAccent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Descubrir restaurantes',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        color: b.onWalletAccent,
                      ),
                    ),
                    Text(
                      'Explora menús de hoy y arma tu pedido',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: b.onWalletAccent.withValues(alpha: 0.8),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.arrow_forward_rounded, size: 18, color: b.onWalletAccent),
            ],
          ),
        ),
      ),
    );
  }
}

class _PendingGroupTableBlock extends StatelessWidget {
  const _PendingGroupTableBlock({
    required this.confirmedCount,
    required this.totalCount,
    required this.restaurantName,
    required this.onOpenMesa,
    required this.onCancelMesa,
  });

  final int confirmedCount;
  final int totalCount;
  final String restaurantName;
  final VoidCallback onOpenMesa;
  final VoidCallback onCancelMesa;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: b.walletAccent.withValues(alpha: 0.25),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.hourglass_top_rounded,
              size: 28,
              color: b.onWalletAccent,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: b.walletAccent.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(AppTheme.buttonRadius),
            ),
            child: Text(
              'Pendiente de confirmación ($confirmedCount/$totalCount)',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                color: b.onWalletAccent,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            restaurantName,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w900,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'El código QR de la mesa se generará automáticamente cuando todos los invitados confirmen su plato.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              height: 1.35,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: onOpenMesa,
            icon: const Icon(Icons.group_outlined, size: 18),
            label: const Text('Ver mesa y compartir'),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: onCancelMesa,
            icon: Icon(Icons.close_rounded, size: 17, color: colors.error),
            label: Text(
              'Cancelar pedido grupal',
              style: TextStyle(color: colors.error),
            ),
          ),
        ],
      ),
    );
  }
}

class _MenuNotPublishedQrBlock extends StatelessWidget {
  final String restaurantId;
  final VoidCallback onRefresh;

  const _MenuNotPublishedQrBlock({
    required this.restaurantId,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: b.walletAccent.withValues(alpha: 0.28),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.schedule_rounded,
              size: 28,
              color: b.onWalletAccent,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '⏳ Menú de hoy aún no disponible',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w900,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'El restaurante todavía no ha publicado el menú del día. Tu QR se activará automáticamente en cuanto lo publiquen.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              height: 1.35,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: onRefresh,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text(
                    'Actualizar',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextButton.icon(
                  onPressed: () =>
                      context.push('/customer/restaurants/$restaurantId'),
                  icon: const Icon(Icons.storefront_outlined, size: 18),
                  label: const Text(
                    'Ver local',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MenuSoldOutQrBlock extends StatelessWidget {
  final String restaurantId;
  final bool hasReservedOrder;
  final VoidCallback? onOpenOrderQr;
  final VoidCallback onRefresh;

  const _MenuSoldOutQrBlock({
    required this.restaurantId,
    required this.hasReservedOrder,
    this.onOpenOrderQr,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: b.dangerContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: b.danger.withValues(alpha: 0.35)),
      ),
      child: Column(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: b.dangerContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.no_meals_rounded,
              size: 28,
              color: b.onDangerContainer,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Almuerzos del día agotados en este local',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w900,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            hasReservedOrder
                ? 'Ya no quedan almuerzos disponibles hoy, pero tu preorden reservada sigue lista para canjear en caja.'
                : 'Todos los platos de hoy se agotaron en cocina. Tu saldo sigue intacto para tu próxima visita.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              height: 1.35,
              color: colors.onSurfaceVariant,
            ),
          ),
          if (hasReservedOrder && onOpenOrderQr != null) ...[
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: onOpenOrderQr,
              icon: const Icon(Icons.qr_code_2_rounded, size: 18),
              label: const Text('Ver QR de mi preorden'),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: onRefresh,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text(
                    'Actualizar',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextButton.icon(
                  onPressed: () =>
                      context.push('/customer/restaurants/$restaurantId'),
                  icon: const Icon(Icons.storefront_outlined, size: 18),
                  label: const Text(
                    'Ver local',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EmptyPlanPrompt extends StatelessWidget {
  const _EmptyPlanPrompt();

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        children: [
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.local_offer_rounded,
              size: 28,
              color: colors.primary,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Todavía no tienes un plan activo',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w900,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Elige un paquete semanal o mensual y presenta tu QR en caja para ahorrar en cada comida.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: () => context.go('/customer/plans'),
              icon: const Icon(Icons.confirmation_number_outlined),
              label: const Text('Ver planes y ahorrar'),
            ),
          ),
        ],
      ),
    );
  }
}

class _Qr extends StatelessWidget {
  final String value;
  final double size;

  const _Qr({required this.value, required this.size});

  @override
  Widget build(BuildContext context) {
    final b = context.bocadooColors;
    return QrImageView(
      data: value.isEmpty ? 'BOCADOO' : value,
      version: QrVersions.auto,
      size: size,
      padding: EdgeInsets.zero,
      backgroundColor: b.qrBackground,
      errorCorrectionLevel: QrErrorCorrectLevel.M,
      eyeStyle: QrEyeStyle(eyeShape: QrEyeShape.square, color: b.qrForeground),
      dataModuleStyle: QrDataModuleStyle(
        dataModuleShape: QrDataModuleShape.square,
        color: b.qrForeground,
      ),
    );
  }
}

class _StampSection extends StatelessWidget {
  final StampCard card;
  final CustomerController controller;

  const _StampSection({required this.card, required this.controller});

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final rows = <List<int>>[];
    for (var i = 1; i <= card.goal; i += 5) {
      rows.add([for (var n = i; n < i + 5 && n <= card.goal; n++) n]);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      card.name,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: colors.primaryContainer,
                      borderRadius: BorderRadius.circular(
                        AppTheme.buttonRadius,
                      ),
                    ),
                    child: Text(
                      '${card.current}/${card.goal}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: colors.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              for (final row in rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (final n in row)
                        _Stamp(number: n, done: n <= card.current),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Text(
                'Premio: ${card.reward}',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(AppTheme.buttonRadius),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.auto_awesome_rounded,
                size: 14,
                color: colors.onPrimaryContainer,
              ),
              const SizedBox(width: 6),
              Text(
                'Tus sellos y premios no caducan',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: colors.onPrimaryContainer,
                ),
              ),
            ],
          ),
        ),
        if (card.rewardsAvailable > 0) ...[
          const SizedBox(height: 12),
          if (ApiCapabilities.claimStampReward)
            ElevatedButton(
              onPressed: () => controller.claimReward(card.restaurantId),
              child: Text(
                card.rewardsAvailable > 1
                    ? 'Reclamar premio (${card.rewardsAvailable} disponibles)'
                    : 'Reclamar premio',
              ),
            )
          else
            Text(
              'Muéstralo en caja.',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: colors.primary,
              ),
            ),
        ],
      ],
    );
  }
}

class _Stamp extends StatelessWidget {
  final int number;
  final bool done;

  const _Stamp({required this.number, required this.done});

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return Container(
      width: 44,
      height: 44,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: done ? colors.primary : colors.surface,
        shape: BoxShape.circle,
        border: done
            ? null
            : Border.all(color: colors.outlineVariant, width: 1.5),
      ),
      child: done
          ? Icon(Icons.check_rounded, size: 22, color: colors.onPrimary)
          : Text(
              '$number',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: colors.onSurfaceVariant,
              ),
            ),
    );
  }
}

class _ExpiredOrderBanner extends StatelessWidget {
  final ActiveOrder order;
  final VoidCallback onNewOrder;
  final VoidCallback onDismiss;

  const _ExpiredOrderBanner({
    required this.order,
    required this.onNewOrder,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    final limit = order.venceEn != null
        ? '${EcuadorTime.formatHhmm(order.venceEn!)} UTC-5'
        : (order.estimatedArrivalLabel ?? '');

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.error.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.timer_off_rounded, size: 20, color: b.danger),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Orden Expirada / Cancelada · #${order.orderNumber}',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    color: colors.onErrorContainer,
                  ),
                ),
              ),
              IconButton(
                onPressed: onDismiss,
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: colors.onErrorContainer,
                ),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            limit.isNotEmpty
                ? 'Tu pedido en ${order.restaurantName} superó la hora límite ($limit) y el QR fue bloqueado.'
                : 'Tu pedido en ${order.restaurantName} expiró y el QR fue bloqueado.',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: colors.onErrorContainer,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: onNewOrder,
              style: FilledButton.styleFrom(
                backgroundColor: colors.error,
                foregroundColor: colors.onError,
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.restaurant_menu_rounded, size: 16),
              label: const Text('Hacer nuevo pedido'),
            ),
          ),
        ],
      ),
    );
  }
}

class _TableButton extends StatelessWidget {
  final bool hasTable;

  const _TableButton({required this.hasTable});

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return OutlinedButton.icon(
      onPressed: () => context.push('/customer/mesa'),
      style: OutlinedButton.styleFrom(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        foregroundColor: colors.onSurface,
        minimumSize: const Size.fromHeight(52),
        side: BorderSide(color: colors.outlineVariant),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      ),
      icon: Icon(Icons.group_outlined, size: 18, color: colors.primary),
      label: Text(hasTable ? 'Mi mesa' : 'Pedido grupal'),
    );
  }
}

class _RecentActivity extends StatelessWidget {
  final List<ActivityItem> items;

  const _RecentActivity({required this.items});

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final b = context.bocadooColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(
          padding: EdgeInsets.only(left: 4, bottom: 8),
          child: SectionLabel('Últimos movimientos'),
        ),
        if (items.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(
              color: Theme.of(context).scaffoldBackgroundColor,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Text(
              'Aún sin movimientos',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: colors.onSurfaceVariant,
              ),
            ),
          )
        else
          for (final t in items.take(5))
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: colors.outlineVariant),
              ),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: colors.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      switch (t.kind) {
                        'plan' => Icons.shopping_bag_outlined,
                        'lunch' => Icons.restaurant_rounded,
                        _ => Icons.receipt_long_outlined,
                      },
                      size: 17,
                      color: colors.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: colors.onSurface,
                          ),
                        ),
                        Text(
                          t.detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    t.value,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w900,
                      color: t.positive ? b.success : colors.onSurface,
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

class _PaseSkeleton extends StatelessWidget {
  const _PaseSkeleton();

  @override
  Widget build(BuildContext context) {
    final b = context.bocadooColors;
    final light = b.imageForeground.withValues(alpha: 0.2);
    return Semantics(
      label: 'Cargando pase',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 300,
            decoration: BoxDecoration(
              gradient: b.heroGradient,
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(40),
              ),
            ),
            padding: EdgeInsets.fromLTRB(
              20,
              MediaQuery.paddingOf(context).top + 16,
              20,
              72,
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: light,
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Container(
                      width: 150,
                      height: 14,
                      decoration: BoxDecoration(
                        color: light,
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ],
                ),
                const Spacer(),
                Container(
                  width: 180,
                  height: 18,
                  decoration: BoxDecoration(
                    color: light,
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  width: 130,
                  height: 48,
                  decoration: BoxDecoration(
                    color: light,
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ],
            ),
          ),
          Transform.translate(
            offset: const Offset(0, -48),
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SkeletonBox(height: 248, radius: 32),
                  SizedBox(height: 16),
                  SkeletonBox(height: 52, radius: 18),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

