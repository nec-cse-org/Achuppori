import 'package:flutter/widgets.dart';

/// True while the tab is hidden or the app is behind another one.
bool get appInBackground => const {
  AppLifecycleState.hidden,
  AppLifecycleState.paused,
}.contains(WidgetsBinding.instance.lifecycleState);
