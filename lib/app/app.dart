import 'package:flutter/material.dart';

import '../features/home/presentation/pages/home_page.dart';

void runBioVultusApp() {
  runApp(const BioVultusApp());
}

class BioVultusApp extends StatelessWidget {
  const BioVultusApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BioVultus',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const HomePage(),
    );
  }
}
