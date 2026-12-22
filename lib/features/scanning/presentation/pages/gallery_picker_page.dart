import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_manager_image_provider/photo_manager_image_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../app/di/api_dependencies.dart';
import '../../../home/presentation/pages/home_page.dart';
import '../../data/face/retinaface_detector.dart';

Future<Uint8List> _decodeAndDownsampleGalleryImage(Uint8List bytes) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) {
    throw StateError('Unable to decode the selected image.');
  }
  const maxDimension = 1280;
  final longest = math.max(decoded.width, decoded.height);
  final resized = longest > maxDimension
      ? img.copyResize(
          decoded,
          width: decoded.width >= decoded.height
              ? maxDimension
              : (decoded.width * maxDimension / decoded.height).round(),
          height: decoded.height > decoded.width
              ? maxDimension
              : (decoded.height * maxDimension / decoded.width).round(),
        )
      : decoded;
  return Uint8List.fromList(img.encodeJpg(resized, quality: 90));
}

/// Image-only device gallery. Returns the selected image path, or null when
/// the user closes the picker without selecting anything.
class GalleryPickerPage extends StatefulWidget {
  const GalleryPickerPage({super.key, this.prewarmedDetector});

  final RetinaFaceDetector? prewarmedDetector;

  @override
  State<GalleryPickerPage> createState() => _GalleryPickerPageState();
}

class _GalleryPickerPageState extends State<GalleryPickerPage> {
  // Same sheet range used by Wrytte's attachment gallery.
  static const double _minimumSheetSize = 0.12;
  static const double _initialSheetSize = 0.68;
  static const double _maximumSheetSize = 0.94;
  static const _permissionPromptCompletedKey =
      'biovultus_visual_media_permission_prompt_completed_v1';
  static Future<PermissionState>? _permissionDecisionInFlight;

  static const _background = Color(0xFF050607);
  static const _surface = Color(0xFF1D1D27);

  List<AssetEntity> _images = const [];
  List<AssetPathEntity> _albums = const [];
  AssetPathEntity? _selectedAlbum;
  bool _loading = true;
  bool _denied = false;
  bool _albumMenuOpen = false;
  final DraggableScrollableController _gallerySheetController =
      DraggableScrollableController();
  bool _galleryHeaderDraggedDown = false;

  @override
  void initState() {
    super.initState();
    _loadImages();
  }

  @override
  void dispose() {
    _gallerySheetController.dispose();
    super.dispose();
  }

  void _dragGalleryHeader(DragUpdateDetails details) {
    if (!_gallerySheetController.isAttached) return;
    final height = MediaQuery.sizeOf(context).height;
    final delta = details.primaryDelta ?? 0;
    if (delta > 0) _galleryHeaderDraggedDown = true;
    final next = (_gallerySheetController.size - delta / math.max(height, 1))
        .clamp(_minimumSheetSize, _maximumSheetSize)
        .toDouble();
    _gallerySheetController.jumpTo(next);
  }

  void _endGalleryHeaderDrag(DragEndDetails details) {
    if (!_gallerySheetController.isAttached) return;
    final velocity = details.primaryVelocity ?? 0;
    final expand = !_galleryHeaderDraggedDown &&
        (velocity < -700 ||
            _gallerySheetController.size >
                (_initialSheetSize + _maximumSheetSize) / 2);
    _galleryHeaderDraggedDown = false;
    _gallerySheetController.animateTo(
      expand ? _maximumSheetSize : _initialSheetSize,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _loadImages() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _denied = false;
      });
    }
    final permission = await _ensurePhotoAccess();
    if (!permission.isAuth && !permission.hasAccess) {
      if (mounted) {
        setState(() {
          _loading = false;
          _denied = true;
        });
      }
      return;
    }

    final albums = await PhotoManager.getAssetPathList(
      type: RequestType.image,
      filterOption: FilterOptionGroup(
        imageOption: const FilterOption(needTitle: true),
        orders: const [
          OrderOption(type: OrderOptionType.createDate, asc: false)
        ],
      ),
    );
    if (albums.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }

    final selected = _selectedAlbum ?? albums.first;
    final images = await selected.getAssetListPaged(page: 0, size: 200);
    if (mounted) {
      setState(() {
        _images = images;
        _albums = albums;
        _selectedAlbum = selected;
        _loading = false;
      });
    }
  }

  /// Mirrors Wrytte's permission flow: serialize the native prompt and show it
  /// at most once. After that, the user must explicitly use Settings/retry;
  /// app lifecycle callbacks never restart this operation.
  Future<PermissionState> _ensurePhotoAccess() {
    final active = _permissionDecisionInFlight;
    if (active != null) return active;

    final decision = _resolvePhotoAccess();
    _permissionDecisionInFlight = decision;
    return decision.whenComplete(() {
      if (identical(_permissionDecisionInFlight, decision)) {
        _permissionDecisionInFlight = null;
      }
    });
  }

  Future<PermissionState> _resolvePhotoAccess() async {
    const requestOption = PermissionRequestOption(
      androidPermission: AndroidPermission(
        type: RequestType.image,
        mediaLocation: false,
      ),
    );
    final current = await PhotoManager.getPermissionState(
      requestOption: requestOption,
    );
    if (current.hasAccess) return current;

    final preferences = await SharedPreferences.getInstance();
    if (preferences.getBool(_permissionPromptCompletedKey) ?? false) {
      return current;
    }

    final requested = await PhotoManager.requestPermissionExtend();
    await preferences.setBool(_permissionPromptCompletedKey, true);
    return requested;
  }

  Future<void> _selectAlbum(AssetPathEntity album) async {
    setState(() {
      _selectedAlbum = album;
      _albumMenuOpen = false;
      _loading = true;
    });
    final images = await album.getAssetListPaged(page: 0, size: 200);
    if (mounted) {
      setState(() {
        _images = images;
        _loading = false;
      });
    }
  }

  Future<void> _selectImage(AssetEntity asset) async {
    final file = await asset.file;
    if (file == null || !mounted) return;
    final thumbnailBytes = await asset.thumbnailDataWithSize(
      const ThumbnailSize(640, 640),
      quality: 90,
    );
    if (!mounted) return;
    final selectedPath = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (_) => GalleryImagePreviewPage(
          imagePath: file.path,
          prewarmedDetector: widget.prewarmedDetector,
          thumbnailBytes: thumbnailBytes,
        ),
      ),
    );
    if (selectedPath != null && mounted) {
      Navigator.of(context).pop(selectedPath);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _background,
      body: SafeArea(
        bottom: false,
        child: DraggableScrollableSheet(
          initialChildSize: _initialSheetSize,
          minChildSize: _minimumSheetSize,
          maxChildSize: _maximumSheetSize,
          controller: _gallerySheetController,
          snap: true,
          snapSizes: const [_initialSheetSize],
          shouldCloseOnMinExtent: false,
          builder: (context, galleryScrollController) => Container(
            decoration: const BoxDecoration(
              color: _surface,
              borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
            ),
            child: Stack(
              children: [
                Column(
                  children: [
                    GestureDetector(
                      onVerticalDragStart: (_) =>
                          _galleryHeaderDraggedDown = false,
                      onVerticalDragUpdate: _dragGalleryHeader,
                      onVerticalDragEnd: _endGalleryHeaderDrag,
                      child: SizedBox(
                        width: double.infinity,
                        height: 132,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            GestureDetector(
                              onTap: () => setState(
                                  () => _albumMenuOpen = !_albumMenuOpen),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    _selectedAlbum?.isAll == true
                                        ? 'Recents'
                                        : (_selectedAlbum?.name ?? 'Recents'),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 20,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  const Icon(Icons.keyboard_arrow_down,
                                      color: Colors.white, size: 28),
                                ],
                              ),
                            ),
                            Positioned(
                              right: 20,
                              top: 16,
                              child: SizedBox(
                                width: 40,
                                height: 40,
                                child: OutlinedButton(
                                  onPressed: () => Navigator.of(context).pop(),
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
                    Expanded(
                      child: _loading
                          ? const Center(child: CircularProgressIndicator())
                          : _denied
                              ? _PermissionMessage(
                                  onRetry: _loadImages,
                                  onOpenSettings: PhotoManager.openSetting,
                                )
                              : _images.isEmpty
                                  ? const Center(
                                      child: Text('No images found',
                                          style:
                                              TextStyle(color: Colors.white)))
                                  : GridView.builder(
                                      controller: galleryScrollController,
                                      padding: EdgeInsets.zero,
                                      itemCount: _images.length,
                                      gridDelegate:
                                          const SliverGridDelegateWithFixedCrossAxisCount(
                                        crossAxisCount: 4,
                                        crossAxisSpacing: 4,
                                        mainAxisSpacing: 4,
                                      ),
                                      itemBuilder: (_, index) {
                                        final asset = _images[index];
                                        return GestureDetector(
                                          onTap: () => _selectImage(asset),
                                          child: AssetEntityImage(
                                            asset,
                                            isOriginal: false,
                                            thumbnailSize:
                                                const ThumbnailSize.square(300),
                                            fit: BoxFit.cover,
                                          ),
                                        );
                                      },
                                    ),
                    ),
                  ],
                ),
                if (_albumMenuOpen)
                  Positioned(
                    top: 136,
                    left: 72,
                    right: 72,
                    child: Container(
                      constraints:
                          const BoxConstraints(maxHeight: 520, maxWidth: 560),
                      decoration: BoxDecoration(
                        color: const Color(0xFF20242A),
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        itemCount: _albums.length,
                        itemBuilder: (_, index) {
                          final album = _albums[index];
                          final selected = album == _selectedAlbum;
                          return ListTile(
                            onTap: () => _selectAlbum(album),
                            leading: FutureBuilder<List<AssetEntity>>(
                              future: album.getAssetListPaged(page: 0, size: 1),
                              builder: (_, snapshot) => SizedBox(
                                width: 52,
                                height: 52,
                                child: snapshot.hasData &&
                                        snapshot.data!.isNotEmpty
                                    ? AssetEntityImage(snapshot.data!.first,
                                        isOriginal: false, fit: BoxFit.cover)
                                    : const ColoredBox(
                                        color: Color(0xFF30343B)),
                              ),
                            ),
                            title: Text(album.isAll ? 'Recents' : album.name,
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 18)),
                            subtitle: FutureBuilder<int>(
                              future: album.assetCountAsync,
                              builder: (_, snapshot) => Text(
                                '${snapshot.data ?? 0} items',
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 14),
                              ),
                            ),
                            trailing: selected
                                ? const Icon(Icons.check,
                                    color: Colors.blueAccent, size: 28)
                                : null,
                          );
                        },
                      ),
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

/// Confirmation screen shown after choosing a photo from the gallery.
class GalleryImagePreviewPage extends StatefulWidget {
  const GalleryImagePreviewPage({
    super.key,
    required this.imagePath,
    this.prewarmedDetector,
    this.thumbnailBytes,
  });

  final String imagePath;
  final RetinaFaceDetector? prewarmedDetector;
  final Uint8List? thumbnailBytes;

  @override
  State<GalleryImagePreviewPage> createState() =>
      _GalleryImagePreviewPageState();
}

class _GalleryImagePreviewPageState extends State<GalleryImagePreviewPage> {
  bool _scanning = false;
  Map<String, dynamic>? _scanResult;
  late final RetinaFaceDetector _faceDetector =
      widget.prewarmedDetector ?? RetinaFaceDetector();
  late final Future<void> _detectorReady;

  static const _surface = Color(0xFF1D1D27);
  static const _blue = Color(0xFF4B9FF5);

  @override
  void initState() {
    super.initState();
    // Load the ONNX session while the preview is visible instead of making
    // the user wait for model initialization after tapping Scan Photo.
    _detectorReady = _faceDetector.initialize();
  }

  @override
  void dispose() {
    if (widget.prewarmedDetector == null) _faceDetector.dispose();
    super.dispose();
  }

  Future<void> _startScan() async {
    if (_scanning) return;
    final scanStartedAt = DateTime.now();
    debugPrint('[GalleryScan] tap scan_photo at=$scanStartedAt');
    setState(() => _scanning = true);
    debugPrint('[GalleryScan] spinner_state=true; waiting for next frame');
    // Let Flutter paint the loading state before image decoding and RetinaFace
    // inference begin on the UI isolate.
    await Future<void>.delayed(Duration.zero);
    debugPrint('[GalleryScan] scan work started; spinner should now be visible '
        'elapsed_ms=${DateTime.now().difference(scanStartedAt).inMilliseconds}');
    try {
      final total = Stopwatch()..start();
      final decodeTimer = Stopwatch()..start();
      debugPrint('[GalleryScan] image_decode START on UI isolate');
      final bytes = widget.thumbnailBytes ??
          Uint8List.fromList(await File(widget.imagePath).readAsBytes());
      final preparedBytes = widget.thumbnailBytes == null
          ? await compute(_decodeAndDownsampleGalleryImage, bytes)
          : bytes;
      final decoded = img.decodeImage(preparedBytes);
      decodeTimer.stop();
      debugPrint('[GalleryScan] image_decode END; UI isolate was busy '
          'elapsed_ms=${decodeTimer.elapsedMilliseconds}');
      debugPrint('[BiometricTiming] gallery stage=image_decode '
          'ms=${decodeTimer.elapsedMilliseconds} bytes=${bytes.length}');
      if (decoded == null) {
        throw StateError('Unable to decode the prepared image.');
      }
      final readyTimer = Stopwatch()..start();
      await _detectorReady;
      readyTimer.stop();
      debugPrint('[BiometricTiming] gallery stage=retinaface_ready '
          'ms=${readyTimer.elapsedMilliseconds}');
      final retinaTimer = Stopwatch()..start();
      debugPrint('[GalleryScan] retinaface_detect START');
      final faces = await _faceDetector.detect(decoded);
      retinaTimer.stop();
      debugPrint('[GalleryScan] retinaface_detect END '
          'elapsed_ms=${retinaTimer.elapsedMilliseconds}');
      debugPrint('[BiometricTiming] gallery stage=retinaface_detect '
          'ms=${retinaTimer.elapsedMilliseconds} faces=${faces.length}');
      if (faces.isEmpty) {
        throw StateError('No face detected in the selected image.');
      }
      final face = faces.first;
      final crop = _faceCrop(decoded, face);
      final cropBytes = img.encodeJpg(crop, quality: 90);
      if (const bool.fromEnvironment('BIOMETRIC_DEBUG_IMAGES')) {
        const padding = 0.20;
        final side = math.max(face.width, face.height) * (1 + padding * 2);
        final cropLeft =
            (face.centerX - side / 2).round().clamp(0, decoded.width - 1);
        final cropTop =
            (face.centerY - side / 2).round().clamp(0, decoded.height - 1);
        final landmarks = <String, List<double>>{
          'leftEye': [
            face.landmarks.leftEye.x - cropLeft,
            face.landmarks.leftEye.y - cropTop
          ],
          'rightEye': [
            face.landmarks.rightEye.x - cropLeft,
            face.landmarks.rightEye.y - cropTop
          ],
          'nose': [
            face.landmarks.nose.x - cropLeft,
            face.landmarks.nose.y - cropTop
          ],
          'leftMouth': [
            face.landmarks.leftMouth.x - cropLeft,
            face.landmarks.leftMouth.y - cropTop
          ],
          'rightMouth': [
            face.landmarks.rightMouth.x - cropLeft,
            face.landmarks.rightMouth.y - cropTop
          ],
        };
        unawaited(() async {
          try {
            final debugPath =
                await ApiDependencies.apiClient.uploadFacePipelineDebug(
              original: preparedBytes,
              crop: cropBytes,
              landmarks: jsonEncode(landmarks),
            );
            debugPrint('[FacePipelineDebug] server_path=$debugPath');
          } catch (error) {
            debugPrint('[FacePipelineDebug] upload_failed=$error');
          }
        }());
      }
      final requestTimer = Stopwatch()..start();
      debugPrint('[GalleryScan] face_match_request START');
      final result =
          await ApiDependencies.apiClient.matchFaceImageBytes(cropBytes);
      requestTimer.stop();
      debugPrint('[GalleryScan] face_match_request END '
          'elapsed_ms=${requestTimer.elapsedMilliseconds}');
      total.stop();
      debugPrint('[BiometricTiming] gallery stage=face_match_request '
          'ms=${requestTimer.elapsedMilliseconds}');
      debugPrint(
          '[BiometricTiming] gallery stage=total ms=${total.elapsedMilliseconds}');
      if (mounted) setState(() => _scanResult = result);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$error')),
        );
      }
    } finally {
      debugPrint('[GalleryScan] spinner_state=false '
          'total_elapsed_ms=${DateTime.now().difference(scanStartedAt).inMilliseconds}');
      if (mounted) setState(() => _scanning = false);
    }
  }

  img.Image _faceCrop(img.Image image, FaceDetection face) {
    const padding = 0.20;
    final side = math.max(face.width, face.height) * (1 + padding * 2);
    final left = (face.centerX - side / 2).round().clamp(0, image.width - 1);
    final top = (face.centerY - side / 2).round().clamp(0, image.height - 1);
    final right =
        (face.centerX + side / 2).round().clamp(left + 1, image.width);
    final bottom =
        (face.centerY + side / 2).round().clamp(top + 1, image.height);
    return img.copyCrop(
      image,
      x: left,
      y: top,
      width: right - left,
      height: bottom - top,
    );
  }

  void _goHome() {
    debugPrint('[GalleryResult] close_to_home');
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const HomePage()),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_scanResult != null) return _buildResult(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (context, constraints) => Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              height: constraints.maxHeight * 0.85,
              decoration: const BoxDecoration(
                color: _surface,
                borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
              ),
              child: Column(
                children: [
                  Align(
                    alignment: Alignment.topRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 16, right: 20),
                      child: SizedBox(
                        width: 40,
                        height: 40,
                        child: OutlinedButton(
                          onPressed: _goHome,
                          style: OutlinedButton.styleFrom(
                            shape: const CircleBorder(),
                            side: const BorderSide(color: Color(0xFF3A3F46)),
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
                  ),
                  const SizedBox(height: 28),
                  Expanded(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: Image.file(
                        File(widget.imagePath),
                        width: double.infinity,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Text('Unable to load image',
                              style: TextStyle(color: Colors.white)),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 20, 22, 80),
                    child: SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: FilledButton.icon(
                        onPressed: _scanning ? () {} : _startScan,
                        icon: _scanning
                            ? const SizedBox(
                                width: 30,
                                height: 30,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 3,
                                ),
                              )
                            : SvgPicture.asset(
                                'assets/icons/Scan person.svg',
                                width: 30,
                                height: 30,
                              ),
                        label: Text(
                          _scanning ? '' : 'Scan Photo',
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: _blue,
                          foregroundColor: Colors.white,
                          shape: const StadiumBorder(),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildResult(BuildContext context) {
    final candidates =
        (_scanResult!['candidates'] as List?)?.whereType<Map>().toList() ??
            const [];
    final person = candidates.isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(
            candidates.first['personData'] as Map? ?? {});
    String value(List<String> keys) =>
        keys
            .map((key) => person[key])
            .where((v) => v != null)
            .firstOrNull
            ?.toString() ??
        '';

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            width: double.infinity,
            height: MediaQuery.sizeOf(context).height * 0.70,
            decoration: const BoxDecoration(
              color: _surface,
              borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
            ),
            child: Stack(
              children: [
                Positioned.fill(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(32, 55, 32, 32),
                    child: Column(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: widget.thumbnailBytes != null
                              ? Image.memory(
                                  widget.thumbnailBytes!,
                                  width: 108,
                                  height: 125,
                                  fit: BoxFit.cover,
                                  alignment: Alignment.topCenter,
                                )
                              : Image.file(
                                  File(widget.imagePath),
                                  width: 108,
                                  height: 125,
                                  fit: BoxFit.cover,
                                  alignment: Alignment.topCenter,
                                ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _resultDate(),
                          style: const TextStyle(
                              color: Colors.blueAccent, fontSize: 16),
                        ),
                        SizedBox(height: candidates.isEmpty ? 70 : 34),
                        if (candidates.isEmpty)
                          const Text(
                            'Unknown',
                            style: TextStyle(
                                color: Colors.blueAccent, fontSize: 20),
                          )
                        else
                          SizedBox(
                            width: double.infinity,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _resultLine(
                                    'Name', value(['name', 'firstName'])),
                                _resultLine(
                                    'Middle name', value(['middleName'])),
                                _resultLine('Last name',
                                    value(['lastName', 'surname'])),
                                _resultLine('ID number',
                                    value(['idNumber', 'nationalId', 'id'])),
                                _resultLine('Age', value(['age'])),
                                _resultLine('Gender', value(['gender'])),
                                _resultLine('Address', value(['address'])),
                                _resultLine('Other one', value(['otherOne'])),
                                _resultLine('Other two', value(['otherTwo'])),
                                _statusLine(value(['status'])),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                // Placed last so it sits above the scroll view and gets taps.
                Positioned(
                  top: 25,
                  right: 22,
                  width: 40,
                  height: 40,
                  child: OutlinedButton(
                    onPressed: _goHome,
                    style: OutlinedButton.styleFrom(
                      shape: const CircleBorder(),
                      padding: EdgeInsets.zero,
                    ),
                    child: SvgPicture.asset(
                      'assets/icons/X Cancel icon .svg',
                      width: 20,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _resultDate() {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Date: ${two(now.day)}.${two(now.month)}.${two(now.year % 100)} '
        '${two(now.hour)}:${two(now.minute)}';
  }

  Widget _resultLine(String label, String value) {
    if (value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text.rich(TextSpan(children: [
        TextSpan(
            text: '$label: ',
            style: const TextStyle(color: Colors.blueAccent, fontSize: 18)),
        TextSpan(
            text: value,
            style: const TextStyle(color: Colors.white, fontSize: 18)),
      ])),
    );
  }

  Widget _statusLine(String raw) {
    final status = raw.trim().isEmpty ? '0' : raw.trim();
    final normalized = status.toLowerCase();
    final color = normalized == 'wanted' || normalized == 'arrest'
        ? Colors.red
        : normalized == 'missed'
            ? Colors.yellow
            : Colors.white;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text.rich(TextSpan(children: [
        const TextSpan(
            text: 'Status: ',
            style: TextStyle(color: Colors.blueAccent, fontSize: 18)),
        TextSpan(text: status, style: TextStyle(color: color, fontSize: 18)),
      ])),
    );
  }
}

class GalleryScanPage extends StatefulWidget {
  const GalleryScanPage({super.key, required this.imagePath});
  final String imagePath;

  @override
  State<GalleryScanPage> createState() => _GalleryScanPageState();
}

class _GalleryScanPageState extends State<GalleryScanPage> {
  Map<String, dynamic>? _result;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    try {
      final result =
          await ApiDependencies.apiClient.matchFaceImage(widget.imagePath);
      if (mounted) setState(() => _result = result);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidates =
        (_result?['candidates'] as List?)?.whereType<Map>().toList() ??
            const [];
    final person = candidates.isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(
            candidates.first['personData'] as Map? ?? {});
    return Scaffold(
      backgroundColor: const Color(0xFF050607),
      body: SafeArea(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            height: MediaQuery.sizeOf(context).height * 0.85,
            decoration: const BoxDecoration(
              color: Color(0xFF20242A),
              borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
            ),
            child: Column(children: [
              Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: IconButton(
                    onPressed: () {
                      debugPrint('[GalleryResult] close_to_home');
                      Navigator.of(context, rootNavigator: true)
                          .pushAndRemoveUntil(
                        MaterialPageRoute(builder: (_) => const HomePage()),
                        (route) => false,
                      );
                    },
                    icon:
                        const Icon(Icons.close, color: Colors.white, size: 36),
                  ),
                ),
              ),
              if (_result == null && _error == null) ...[
                Expanded(
                    child: Image.file(File(widget.imagePath),
                        fit: BoxFit.contain)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(32, 28, 32, 100),
                  child: SizedBox(
                    width: double.infinity,
                    height: 58,
                    child: FilledButton(
                      onPressed: null,
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF4B9FF5),
                        disabledBackgroundColor: const Color(0xFF4B9FF5),
                        shape: const StadiumBorder(),
                      ),
                      child: const SizedBox(
                        width: 34,
                        height: 34,
                        child: CircularProgressIndicator(
                          color: Colors.white,
                          strokeWidth: 4,
                        ),
                      ),
                    ),
                  ),
                ),
              ] else ...[
                const SizedBox(height: 20),
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.file(
                    File(widget.imagePath),
                    width: 108,
                    height: 125,
                    fit: BoxFit.cover,
                    alignment: Alignment.topCenter,
                  ),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(_error!,
                        style: const TextStyle(color: Colors.white)),
                  )
                else
                  Padding(
                      padding: const EdgeInsets.all(24),
                      child: _details(person)),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _details(Map<String, dynamic> person) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _text('Date', DateTime.now().toString().substring(0, 16)),
        _text('Name', '${person['name'] ?? person['firstName'] ?? ''}'),
        _text('Last name', '${person['lastName'] ?? person['surname'] ?? ''}'),
        _text('ID number', '${person['idNumber'] ?? person['id'] ?? ''}'),
        _text('Status', '${person['status'] ?? ''}'),
      ]);

  Widget _text(String label, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text.rich(TextSpan(children: [
          TextSpan(
              text: '$label: ',
              style: const TextStyle(color: Colors.blueAccent, fontSize: 18)),
          TextSpan(
              text: value,
              style: const TextStyle(color: Colors.white, fontSize: 18)),
        ])),
      );
}

class _PermissionMessage extends StatelessWidget {
  const _PermissionMessage({
    required this.onRetry,
    required this.onOpenSettings,
  });

  final VoidCallback onRetry;
  final Future<void> Function() onOpenSettings;

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Photo access is required to open the gallery.',
                style: TextStyle(color: Colors.white)),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: onRetry,
              child: const Text('Try again'),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: onOpenSettings,
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
}