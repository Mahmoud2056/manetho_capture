import 'package:flutter/material.dart';

import 'features/capture/capture_screen.dart';

class ManethoCaptureApp extends StatelessWidget {
  const ManethoCaptureApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Manetho Capture',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF22C55E),
          surface: Color(0xFF111827),
        ),
      ),
      home: const CaptureScreen(),
    );
  }
}
