import 'package:flutter/material.dart';

import 'poc_home.dart';
import 'theme/offshare_tokens.dart';

void main() {
  runApp(const OffShareApp());
}

class OffShareApp extends StatelessWidget {
  const OffShareApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OffShare',
      debugShowCheckedModeBanner: false,
      theme: OffShareTokens.buildTheme(Brightness.light),
      darkTheme: OffShareTokens.buildTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      home: const OffShareHomePage(),
    );
  }
}
