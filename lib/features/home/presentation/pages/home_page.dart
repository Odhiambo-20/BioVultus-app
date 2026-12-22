import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../scanning/presentation/pages/camera_scan_page.dart';
import '../../../scanning/presentation/pages/gallery_picker_page.dart';
import '../../../scanning/data/face/retinaface_detector.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _selectedIndex = 0;
  final List<Map<String, dynamic>> _scans = [];
  static const _scansStorageKey = 'biovultus_local_scans';

  static const _background = Color(0xFF050607);
  static const _searchBackground = Color(0xFF22252B);
  static const _mutedText = Color(0xFFB4B5B9);
  static const _scanBlue = Color(0xFF459EF2);

  @override
  void initState() {
    super.initState();
    _loadScans();
  }

  Future<void> _loadScans() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_scansStorageKey);
    if (raw == null || !mounted) return;
    try {
      final decoded = jsonDecode(raw) as List;
      setState(() {
        _scans
          ..clear()
          ..addAll(decoded.whereType<Map>().map((scan) => Map<String, dynamic>.from(scan)));
      });
    } catch (_) {}
  }

  Future<void> _saveScans() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(_scansStorageKey, jsonEncode(_scans));
  }

  void _selectTab(int index) {
    setState(() => _selectedIndex = index);
  }

  void _openSettings() {
    // Keep the shell and bottom navigation mounted. Only replace the page
    // content so navigation does not disappear or create a second navbar.
    _selectTab(2);
  }

  @override
  Widget build(BuildContext context) {
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      systemNavigationBarColor: Color(0xFF050607),
      systemNavigationBarIconBrightness: Brightness.light,
      systemNavigationBarContrastEnforced: false,
    ));
    return Scaffold(
      backgroundColor: _background,
      body: SafeArea(
        bottom: true,
        child: Column(
          children: [
            Expanded(child: _buildContent()),
            _buildBottomNavigation(),
          ],
        ),
      ),
    );
  }

  Widget _buildContent() {
    if (_selectedIndex == 2) {
      return const SizedBox.expand();
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 26),
          child: _buildSearchField(),
        ),
        Expanded(child: _scans.isEmpty ? const Center(child: Text('No lists yet', style: TextStyle(color: _mutedText, fontSize: 13))) : ListView.builder(itemCount: _scans.length, itemBuilder: (_, i) => _scanTile(i))),
      ],
    );
  }

  Widget _buildSearchField() {
    return Semantics(
      label: 'Search lists',
      textField: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Container(
          height: 44,
          decoration: BoxDecoration(
            color: _searchBackground,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              const TextField(
                readOnly: true,
                style: TextStyle(color: Colors.white, fontSize: 15),
                cursorColor: Colors.white,
                decoration: InputDecoration(
                  isCollapsed: true,
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(horizontal: 12),
                ),
              ),
              IgnorePointer(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SvgPicture.asset(
                      'assets/icons/Search icon new.svg',
                      width: 18,
                      height: 18,
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      'Search',
                      style: TextStyle(
                        color: _mutedText,
                        fontSize: 15,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomNavigation() {
    return Container(
      // The scan control and its label need more vertical space than the
      // system-safe navigation area provides on smaller Android devices.
      height: 100,
      decoration: const BoxDecoration(
        color: _background,
        border: Border(top: BorderSide(color: Color(0xFF202328), width: 1)),
      ),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: _NavigationItem(
              label: 'Home',
              selected: _selectedIndex == 0,
              iconPath: _selectedIndex == 0
                  ? 'assets/icons/Home tapped.svg'
                  : 'assets/icons/Home untapped.svg',
              onTap: () => _selectTab(0),
            ),
          ),
          Expanded(
            child: _ScanNavigationItem(
              selected: _selectedIndex == 1,
              onTap: _showScanOptions,
            ),
          ),
          Expanded(
            child: _NavigationItem(
              label: 'Settings',
              selected: _selectedIndex == 2,
              iconPath: _selectedIndex == 2
                  ? 'assets/icons/Settings tapped Biovultus.svg'
                  : 'assets/icons/Settings for Biovultus.svg',
              onTap: _openSettings,
            ),
          ),
        ],
      ),
    );
  }

  void _showScanOptions() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) => _ScanOptionsSheet(
        onCameraTap: () {
          Navigator.of(context).pop();
          _openCamera();
        },
        onGalleryTap: () {
          Navigator.of(context).pop();
          _openGallery();
        },
      ),
    );
  }

  Future<void> _openGallery() async {
    final detector = RetinaFaceDetector();
    // Warm RetinaFace without delaying the Gallery route animation.
    unawaited(detector.initialize());
    // Start the same camera-plugin permission flow used by CameraScanPage,
    // without delaying the Gallery route.
    unawaited(_requestCameraPermission());
    try {
      await Navigator.of(context).push<String>(
        MaterialPageRoute<String>(
          builder: (_) => GalleryPickerPage(prewarmedDetector: detector),
        ),
      );
    } finally {
      detector.dispose();
    }
  }

  Future<void> _requestCameraPermission() async {
    try {
      await availableCameras();
    } catch (error) {
      debugPrint('[Gallery] camera permission/request failed: $error');
    }
  }

  Future<void> _openCamera() async {
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute<Map<String, dynamic>>(builder: (_) => CameraScanPage(
        onScanComplete: (scan) {
          if (mounted) {
            setState(() => _scans.insert(0, scan));
            _saveScans();
          }
        },
      )),
    );
    if (result != null && mounted) setState(() => _scans.insert(0, result));
  }

  Widget _scanTile(int index) {
    final scan = _scans[index];
    final person = Map<String, dynamic>.from(scan['personData'] as Map? ?? {});
    final rawStatus = '${person['status'] ?? ''}'.trim();
    final status = rawStatus.isEmpty ? '0' : rawStatus;
    final normalizedStatus = status.toLowerCase();
    final statusColor = rawStatus.isEmpty
        ? Colors.white
        : (normalizedStatus == 'wanted' || normalizedStatus == 'arrest')
            ? Colors.red
            : Colors.yellow;
    final date = DateTime.tryParse('${scan['scannedAt']}') ?? DateTime.now();
    return GestureDetector(
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => _ScanDetailsPage(scan: scan))),
      child: Container(
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Color(0xFF202328), width: 1)),
        ),
        padding: const EdgeInsets.fromLTRB(10, 20, 10, 22),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (scan['imagePath'] is String && File(scan['imagePath'] as String).existsSync())
          Padding(
            padding: const EdgeInsets.only(right: 20),
            child: Image.file(
              File(scan['imagePath'] as String),
              width: 70,
              height: 72,
              fit: BoxFit.cover,
            ),
          )
        else
          const SizedBox(width: 8),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _info('Name', person['name'] ?? person['firstName']),
          _info('Middle name', person['middleName']),
          _info('Last name', person['lastName'] ?? person['surname']),
          _info('ID number', person['idNumber'] ?? person['id']),
          _info('Age', person['age']),
          _info('Gender', person['gender']),
          _info('Address', person['address']),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text.rich(TextSpan(children: [
              const TextSpan(text: 'Status: ', style: TextStyle(color: _scanBlue, fontSize: 16)),
              TextSpan(text: status, style: TextStyle(color: statusColor, fontSize: 16)),
            ])),
          ),
          Transform.translate(
            offset: const Offset(45, 10),
            child: Align(
              alignment: Alignment.centerRight,
              child: Text(
                'Date: ${date.day.toString().padLeft(2, '0')}.${date.month.toString().padLeft(2, '0')}.${date.year.toString().substring(2)} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}',
                style: const TextStyle(color: _scanBlue, fontSize: 16),
              ),
            ),
          ),
        ])),
        IconButton(
          onPressed: () {
            setState(() => _scans.removeAt(index));
            _saveScans();
          },
          icon: SvgPicture.asset(
            'assets/icons/Delete icon.svg',
            width: 24,
            height: 24,
            colorFilter: const ColorFilter.mode(Colors.white, BlendMode.srcIn),
          ),
        ),
      ]),
      ),
    );
  }

  Widget _info(String label, dynamic value) {
    if (value == null || '$value'.trim().isEmpty) return const SizedBox.shrink();
    return Text.rich(TextSpan(children: [TextSpan(text: '$label: ', style: const TextStyle(color: _scanBlue, fontSize: 16)), TextSpan(text: '$value', style: const TextStyle(color: Colors.white, fontSize: 16))]));
  }
}

class _SettingsPage extends StatelessWidget {
  const _SettingsPage({required this.onScanTap});

  final VoidCallback? onScanTap;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF050607),
      body: const SizedBox.expand(),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Container(
        height: 100,
        decoration: const BoxDecoration(
          color: Color(0xFF050607),
          border: Border(top: BorderSide(color: Color(0xFF202328), width: 1)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _NavigationItem(
                label: 'Home',
                selected: false,
                iconPath: 'assets/icons/Home untapped.svg',
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            Expanded(
              child: _ScanNavigationItem(
                selected: false,
                onTap: onScanTap ?? () {},
              ),
            ),
            Expanded(
              child: _NavigationItem(
                label: 'Settings',
                selected: true,
                iconPath: 'assets/icons/Settings tapped Biovultus.svg',
                onTap: () {},
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}

class _ScanDetailsPage extends StatelessWidget {
  const _ScanDetailsPage({required this.scan});

  final Map<String, dynamic> scan;

  @override
  Widget build(BuildContext context) {
    final p = Map<String, dynamic>.from(scan['personData'] as Map? ?? {});
    const orderedKeys = [
      'firstName', 'lastName', 'middleName', 'gender', 'age',
      'address', 'idNumber', 'status', 'date',
    ];
    final imagePath = scan['imagePath'];
    final hasImage = imagePath is String && File(imagePath).existsSync();
    final scannedAt = DateTime.tryParse('${scan['scannedAt']}') ?? DateTime.now();

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: MediaQuery.sizeOf(context).height * 0.15,
            left: 0,
            right: 0,
            bottom: 0,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragStart: (_) {},
              onVerticalDragUpdate: (_) {},
              onVerticalDragEnd: (_) {},
              child: Container(
          decoration: const BoxDecoration(
            color: Color(0xFF1D1D27),
            borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
          ),
          clipBehavior: Clip.hardEdge,
          child: Stack(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 80, 24, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                  if (hasImage)
                    Center(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.file(
                          File(imagePath as String),
                          width: 108,
                          height: 125,
                          fit: BoxFit.cover,
                          alignment: Alignment.topCenter,
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  Center(
                    child: Text(
                      'Date: ${scannedAt.day.toString().padLeft(2, '0')}.${scannedAt.month.toString().padLeft(2, '0')}.${(scannedAt.year % 100).toString().padLeft(2, '0')} ${scannedAt.hour.toString().padLeft(2, '0')}:${scannedAt.minute.toString().padLeft(2, '0')}',
                      style: const TextStyle(color: Color(0xFF459EF2), fontSize: 16),
                    ),
                  ),
                  const SizedBox(height: 34),
                  ...orderedKeys
                      .where((key) => p.containsKey(key) &&
                          (key == 'status' ||
                              '${p[key] ?? ''}'.trim().isNotEmpty))
                      .map((key) => MapEntry(
                            key,
                            key == 'status' &&
                                    '${p[key] ?? ''}'.trim().isEmpty
                                ? '0'
                                : p[key],
                          ))
                      .map(
                        (entry) => Transform.translate(
                          offset: const Offset(20, 0),
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: '${_prettyFieldName(entry.key)}: ',
                                    style: const TextStyle(
                                      color: Color(0xFF459EF2),
                                      fontSize: 16,
                                    ),
                                  ),
                                  TextSpan(
                                    text: '${entry.value ?? ''}',
                                    style: TextStyle(
                                      color: entry.key == 'status'
                                          ? _statusColor('${entry.value}')
                                          : Colors.white,
                                      fontSize: 16,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Positioned(
                top: 16,
                right: 16,
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context)
                        .popUntil((route) => route.isFirst),
                    style: OutlinedButton.styleFrom(
                      shape: const CircleBorder(),
                      side: const BorderSide(
                        color: Color(0xFF3A3F46),
                        width: 1.5,
                      ),
                      padding: EdgeInsets.zero,
                    ),
                    child: SvgPicture.asset(
                      'assets/icons/X Cancel icon .svg',
                      width: 20,
                      height: 20,
                    ),
                  ),
                ),
              ),
            ],
          ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Color _statusColor(String value) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'wanted' || normalized == 'arrest') return Colors.red;
    if (normalized.isEmpty || normalized == '0') return Colors.white;
    return Colors.yellow;
  }

  String _prettyFieldName(String key) {
    const names = {
      'firstName': 'First name',
      'lastName': 'Last name',
      'middleName': 'Middle name',
      'idNumber': 'ID number',
    };
    return names[key] ?? key[0].toUpperCase() + key.substring(1);
  }
}

class _ScanOptionsSheet extends StatelessWidget {
  const _ScanOptionsSheet({required this.onCameraTap, required this.onGalleryTap});

  final VoidCallback onCameraTap;
  final VoidCallback onGalleryTap;

  static const _sheetColor = Color(0xFF1D1D27);

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        decoration: const BoxDecoration(
          color: _sheetColor,
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.fromLTRB(38, 28, 28, 34),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Spacer(),
                _SheetIconButton(
                  assetPath: 'assets/icons/X Cancel icon .svg',
                  onTap: null,
                  size: 26,
                ),
              ],
            ),
            const SizedBox(height: 4),
            _ScanOption(
              label: 'Camera',
              assetPath: 'assets/icons/Camera icon fill.svg',
              onTap: onCameraTap,
            ),
            const SizedBox(height: 38),
            _ScanOption(
              label: 'Gallery',
              assetPath: 'assets/icons/Gallery icon Blue.svg',
              onTap: onGalleryTap,
            ),
          ],
        ),
      ),
    );
  }
}

class _ScanOption extends StatelessWidget {
  const _ScanOption({
    required this.label,
    required this.assetPath,
    required this.onTap,
  });

  final String label;
  final String assetPath;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Row(
          children: [
            ColorFiltered(
              colorFilter: const ColorFilter.mode(
                Colors.white,
                BlendMode.srcIn,
              ),
              child: SvgPicture.asset(assetPath, width: 32, height: 32),
            ),
            const SizedBox(width: 26),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SheetIconButton extends StatelessWidget {
  const _SheetIconButton({
    required this.assetPath,
    required this.onTap,
    required this.size,
  });

  final String assetPath;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap ?? () => Navigator.of(context).pop(),
      behavior: HitTestBehavior.opaque,
      child: SvgPicture.asset(assetPath, width: size, height: size),
    );
  }
}

class _NavigationItem extends StatelessWidget {
  const _NavigationItem({
    required this.label,
    required this.iconPath,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String iconPath;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Transform.translate(
          offset: label == 'Home'
              ? const Offset(-30, 0)
              : label == 'Settings'
                  ? const Offset(30, 0)
                  : Offset.zero,
          child: SizedBox(
            width: double.infinity,
            child: Column(
              children: [
                const SizedBox(height: 14),
                SizedBox(
                  width: 24,
                  height: 24,
                  child: SvgPicture.asset(iconPath),
                ),
                const SizedBox(height: 3),
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? Colors.white : const Color(0xFF9A9BA0),
                    fontSize: 13,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ScanNavigationItem extends StatelessWidget {
  const _ScanNavigationItem({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: 'Scan',
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
            height: 112,
            child: Stack(
              alignment: Alignment.topCenter,
              children: [
                Container(
                  width: 68,
                  height: 68,
                  decoration: const BoxDecoration(
                    color: _HomePageState._scanBlue,
                    shape: BoxShape.circle,
                  ),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned(
                        top: 16,
                        width: 22,
                        height: 22,
                        child: SvgPicture.asset('assets/icons/Scan person.svg'),
                      ),
                      const Positioned(
                        top: 37,
                        left: 0,
                        right: 0,
                        child: Text(
                          'Scan',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
        ),
      ),
    );
  }
}
