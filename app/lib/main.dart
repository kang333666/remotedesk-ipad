import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/peer_store.dart';
import 'ui/glass_widgets.dart';
import 'ui/home_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: GlacierColors.bgBase,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  final store = RemoteDeskAppStore();
  // Do not block first frame on native init
  store.initialize();
  runApp(RemoteDeskViewerApp(store: store));
}

class RemoteDeskViewerApp extends StatelessWidget {
  final RemoteDeskAppStore store;

  const RemoteDeskViewerApp({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RemoteDesk',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: GlacierColors.bgBase,
        colorScheme: const ColorScheme.dark(
          primary: GlacierColors.accent,
          onPrimary: GlacierColors.accentInk,
          surface: Color(0xFF0A1424),
          inverseSurface: Color(0xF20D1F36),
          onInverseSurface: Colors.white,
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: const Color(0xF20D1F36),
          contentTextStyle: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
          actionTextColor: GlacierColors.accent,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0x665EEAD4)),
          ),
        ),
      ),
      home: HomeScreen(store: store),
    );
  }
}
