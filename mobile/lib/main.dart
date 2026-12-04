import 'dart:async';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'core/analytics/events_service.dart';
import 'core/router/app_router.dart';
import 'core/session/session_notifier.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/theme_provider.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final prevFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    eventsService.trackError(
      'app.error_flutter',
      dedupeKey: details.exception.runtimeType.toString(),
      props: {
        'tipo_error': details.exception.runtimeType.toString(),
        'origen': ?details.library,
      },
    );
    prevFlutterError?.call(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    eventsService.trackError(
      'app.error_async',
      dedupeKey: error.runtimeType.toString(),
      props: {'tipo_error': error.runtimeType.toString()},
    );
    return false;
  };
  eventsService.startLifecycleMonitoring();
  unawaited(sessionNotifier.loadFromStorage());
  runApp(
    const ProviderScope(
      child: BocadooApp(),
    ),
  );
}

class BocadooApp extends ConsumerStatefulWidget {
  const BocadooApp({super.key});

  @override
  ConsumerState<BocadooApp> createState() => _BocadooAppState();
}

class _BocadooAppState extends ConsumerState<BocadooApp>
    with WidgetsBindingObserver {
  int _dynamicColorRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() => _dynamicColorRevision++);
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(themeModeProvider);
    return DynamicColorBuilder(
      key: ValueKey(_dynamicColorRevision),
      builder: (lightDynamic, darkDynamic) => MaterialApp.router(
        title: 'Bocadoo',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightThemeFor(lightDynamic),
        darkTheme: AppTheme.darkThemeFor(darkDynamic),
        themeMode: themeMode,
        routerConfig: appRouter,
      ),
    );
  }
}
