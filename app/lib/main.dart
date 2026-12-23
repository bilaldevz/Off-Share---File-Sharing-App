import 'package:flutter/material.dart';

import 'poc_home.dart';
import 'theme/offshare_tokens.dart';

void main() {
  runApp(const OffSharePocApp());
}

class OffSharePocApp extends StatelessWidget {
  const OffSharePocApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OffShare §4.14 POC',
      debugShowCheckedModeBanner: false,
      theme: OffShareTokens.buildTheme(Brightness.light),
      darkTheme: OffShareTokens.buildTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      home: const PocHomePage(),
    );
  }
}
