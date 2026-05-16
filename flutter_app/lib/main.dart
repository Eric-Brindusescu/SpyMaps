import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'app_state.dart';
import 'screens/setup_screen.dart';
import 'screens/agent_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Keep screen on while tracking
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarBrightness: Brightness.dark,
    statusBarIconBrightness: Brightness.light,
  ));
  runApp(
    ChangeNotifierProvider(
      create: (_) => AppState(),
      child: const FieldMonitorApp(),
    ),
  );
}

class FieldMonitorApp extends StatelessWidget {
  const FieldMonitorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Field Monitor',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.dark(
          primary: const Color(0xFF58a6ff),
          surface: const Color(0xFF161b22),
        ),
        scaffoldBackgroundColor: const Color(0xFF0d1117),
        fontFamily: 'sans-serif',
      ),
      home: const _Root(),
    );
  }
}

class _Root extends StatelessWidget {
  const _Root();

  @override
  Widget build(BuildContext context) {
    final phase = context.select<AppState, AppPhase>((s) => s.phase);
    return phase == AppPhase.running
        ? const AgentScreen()
        : const SetupScreen();
  }
}
