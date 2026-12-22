import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:biovultus_app/features/scanning/data/face/camera_frame_converter.dart';
import 'package:biovultus_app/features/scanning/data/face/retinaface_detector.dart';
import 'package:biovultus_app/app/di/api_dependencies.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:image/image.dart' as img;

/// RetinaFace only receives frames 0, 3, 6, 9...
const int _frameStride = 3;

/// Glide time between two detections.
const Duration _boxGlide = Duration(milliseconds: 100);

class _IndexedCameraFrame {
  const _IndexedCameraFrame(this.frame, this.index);
  final CameraImage frame;
  final int index;
}

/// Top-level so it can run in a background isolate through compute().
Uint8List _encodeJpg(img.Image image) =>
    Uint8List.fromList(img.encodeJpg(image, quality: 90));

class CameraScanPage extends StatefulWidget {
  const CameraScanPage({super.key, this.onScanComplete});

  final ValueChanged<Map<String, dynamic>>? onScanComplete;

  @override
  State<CameraScanPage> createState() => _CameraScanPageState();
}

class _CameraScanPageState extends State<CameraScanPage> {
  CameraController? _controller;
  List<CameraDescription> _cameras = const [];
  int _cameraIndex = 0;
  bool _loading = true;
  String? _error;
  final RetinaFaceDetector _faceDetector = RetinaFaceDetector();
  // Only the overlay rebuilds when this changes, not the whole page.
  final ValueNotifier<List<FaceDetection>> _faces = ValueNotifier(const []);
  bool _scanning = false;
  int _frameIndex = 0;
  _IndexedCameraFrame? _pendingFrame;
  Completer<void>? _frameWake;
  Future<void>? _frameWorker;
  int _frameWidth = 1;
  int _frameHeight = 1;
  String? _capturedImagePath;
  Uint8List? _capturedImageBytes;
  List<Uint8List> _capturedFaceBytes = const [];
  Map<String, dynamic>? _matchResult;
  bool _matching = false;
  bool _switching = false;
  late final Future<void> _detectorReady;

  @override
  void initState() {
    super.initState();
    _detectorReady = _faceDetector.initialize();
    _initializeCamera();
  }

  Future<void> _initializeCamera() async {
    try {
      _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        throw CameraException('NO_CAMERA', 'No camera is available.');
      }
      // Every new scan must start on the rear camera. Do not silently fall
      // back to the front camera: that would violate the scan workflow.
      final backIndex = _cameras.indexWhere(
        (camera) => camera.lensDirection == CameraLensDirection.back,
      );
      if (backIndex < 0) {
        throw CameraException(
          'NO_BACK_CAMERA',
          'A rear camera is required to start a scan.',
        );
      }
      _cameraIndex = backIndex;
      debugPrint(
        '[CameraScan] opening rear camera index=$_cameraIndex '
        'name=${_cameras[_cameraIndex].name} '
        'lens=${_cameras[_cameraIndex].lensDirection}',
      );
      await _startCamera(_cameras[_cameraIndex]);
    } on CameraException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.description ?? error.code;
        _loading = false;
      });
    }
  }

  Future<void> _startCamera(CameraDescription description) async {
    final oldController = _controller;
    final controller = CameraController(
      description,
      ResolutionPreset.medium,
      enableAudio: false,
      fps: 30,
      imageFormatGroup:
          Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420,
    );
    _controller = controller;
    await oldController?.dispose();
    await controller.initialize();
    await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);
    final minZoom = await controller.getMinZoomLevel();
    final maxZoom = await controller.getMaxZoomLevel();
    // Both rear and front cameras use fixed baseline framing: exactly 1.0x.
    // No camera inherits a previous zoom value or changes zoom while active.
    if (minZoom <= 1.0 && maxZoom >= 1.0) {
      await controller.setZoomLevel(1.0);
    } else {
      throw CameraException(
        'UNSUPPORTED_CAMERA_ZOOM',
        'This camera does not support the required 1.0x zoom.',
      );
    }
    await controller.setFlashMode(FlashMode.off);
    await _detectorReady;
    if (!mounted) return;
    setState(() => _loading = false);
  }

  Future<void> _switchCamera() async {
    if (_switching || _matching || _cameras.length < 2) return;
    final current = _cameras[_cameraIndex];
    final targetDirection = current.lensDirection == CameraLensDirection.back
        ? CameraLensDirection.front
        : CameraLensDirection.back;
    final next = _cameras.indexWhere(
      (camera) => camera.lensDirection == targetDirection,
    );
    if (next < 0) return;

    _switching = true;
    final resumeScanning = _scanning;
    _scanning = false;
    try {
      await _stopStream();
      if (!mounted) return;
      _faces.value = const [];
      setState(() => _loading = true);
      _cameraIndex = next;
      await _startCamera(_cameras[next]);
      if (resumeScanning && mounted) await _startFaceScan();
    } catch (error) {
      debugPrint('[CameraScan] camera switch failed: $error');
      if (mounted) setState(() => _loading = false);
    } finally {
      _switching = false;
    }
  }

  Future<void> _toggleFlash() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final nextMode = controller.value.flashMode == FlashMode.off
        ? FlashMode.torch
        : FlashMode.off;
    await controller.setFlashMode(nextMode);
    if (mounted) setState(() {});
  }

  Future<void> _startFaceScan() async {
    final controller = _controller;
    if (_scanning || controller == null || !controller.value.isInitialized) {
      return;
    }
    try {
      _faces.value = const [];
      _frameIndex = 0;
      _pendingFrame = null;
      setState(() => _scanning = true);
      _frameWorker ??= _runRetinaFaceWorker();
      await controller.startImageStream(_onCameraFrame);
      debugPrint('[CameraScan] image stream started '
          'lens=${controller.description.lensDirection}');
    } catch (error) {
      debugPrint('[CameraScan] image stream start failed: $error');
      if (mounted) {
        setState(() {
          _scanning = false;
          _faces.value = const [];
        });
      }
    }
  }

  Future<void> _stopStream() async {
    _scanning = false;
    _pendingFrame = null;
    _frameWake?.complete();
    _frameWake = null;
    final controller = _controller;
    if (controller != null && controller.value.isStreamingImages) {
      await controller.stopImageStream();
    }
  }

  /// Runs alongside the live stream, so the square keeps following the face
  /// until the backend answers.
  Future<void> _captureCandidates(
      List<FaceDetection> detections, img.Image sourceImage) async {
    if (_matching) return;
    _matching = true;
    debugPrint('[FaceBatch] detected_faces=${detections.length} '
        'source=${sourceImage.width}x${sourceImage.height}');
    try {
      final faceBytes = <Uint8List>[];
      for (final detection in detections) {
        final crop = _faceCrop(sourceImage, detection);
        final cropBytes = await compute(_encodeJpg, crop);
        faceBytes.add(cropBytes);
        final cropLeft = (detection.centerX - math.max(detection.width, detection.height) * 1.2 / 2)
            .round().clamp(0, sourceImage.width - 1);
        final cropTop = (detection.centerY - math.max(detection.width, detection.height) * 1.2 / 2)
            .round().clamp(0, sourceImage.height - 1);
        final landmarks = <String, List<double>>{
          'leftEye': [detection.landmarks.leftEye.x - cropLeft, detection.landmarks.leftEye.y - cropTop],
          'rightEye': [detection.landmarks.rightEye.x - cropLeft, detection.landmarks.rightEye.y - cropTop],
          'nose': [detection.landmarks.nose.x - cropLeft, detection.landmarks.nose.y - cropTop],
          'leftMouth': [detection.landmarks.leftMouth.x - cropLeft, detection.landmarks.leftMouth.y - cropTop],
          'rightMouth': [detection.landmarks.rightMouth.x - cropLeft, detection.landmarks.rightMouth.y - cropTop],
        };
        if (const bool.fromEnvironment('BIOMETRIC_DEBUG_IMAGES')) {
          unawaited(() async {
            try {
              final debugPath = await ApiDependencies.apiClient.uploadFacePipelineDebug(
                original: await compute(_encodeJpg, sourceImage),
                crop: cropBytes,
                landmarks: jsonEncode(landmarks),
              );
              debugPrint('[FacePipelineDebug] server_path=$debugPath');
            } catch (error) {
              debugPrint('[FacePipelineDebug] upload_failed=$error');
            }
          }());
        }
      }
      debugPrint('[FaceBatch] crops_encoded=${faceBytes.length} '
          'bytes=${faceBytes.map((bytes) => bytes.length).join(',')}');

      final requestTimer = Stopwatch()..start();
      debugPrint('[FaceBatch] backend_request START '
          'batch_size=${faceBytes.length}');
      final responses =
          await ApiDependencies.apiClient.matchFaceImageBytesBatch(faceBytes);
      debugPrint('[FaceBatch] backend_request END '
          'batch_size=${faceBytes.length} responses=${responses.length} '
          'elapsed_ms=${requestTimer.elapsedMilliseconds}');

      final matches = <Map<String, dynamic>>[];
      for (final result in responses) {
        final candidates = result['candidates'];
        if (candidates is List) {
          for (final candidate in candidates.whereType<Map>()) {
            matches.add(Map<String, dynamic>.from(candidate));
          }
        }
      }
      final unique = <String, Map<String, dynamic>>{};
      for (final match in matches) {
        final id = '${match['personId'] ?? unique.length}';
        unique[id] = match;
      }
      debugPrint('[FaceBatch] candidates_returned=${matches.length} '
          'unique=${unique.length}');
      final result = <String, dynamic>{
        'status': unique.isEmpty ? 'NO_MATCH' : 'CANDIDATE_FOUND',
        'candidates': unique.values.toList(),
      };
      if (!mounted) return;

      // Save the exact upright frame RetinaFace used. No takePicture(), so
      // the stream does not have to stop before sending.
      final file = File('${Directory.systemTemp.path}/scan_'
          '${DateTime.now().microsecondsSinceEpoch}.jpg');
      await file.writeAsBytes(await compute(_encodeJpg, sourceImage));

      _scanning = false;
      await _stopStream();
      if (!mounted) {
        await file.delete();
        return;
      }
      _faces.value = const [];
      setState(() {
        _capturedImagePath = file.path;
        _capturedImageBytes = null;
        _capturedFaceBytes = faceBytes;
        _matchResult = result;
      });
      debugPrint('[FaceBatch] popup_display people=${unique.length} '
          'local_crops=${faceBytes.length}');
    } catch (error) {
      debugPrint('AdaFace matching failed: $error');
      _scanning = false;
      await _stopStream();
      if (mounted) {
        _faces.value = const [];
        setState(() {});
      }
    } finally {
      _matching = false;
    }
  }

  img.Image _faceCrop(img.Image image, FaceDetection face) {
    const padding = 0.20;
    final side = math.max(face.width, face.height) * (1 + padding * 2);
    final left = (face.centerX - side / 2).round().clamp(0, image.width - 1);
    final top = (face.centerY - side / 2).round().clamp(0, image.height - 1);
    final right = (face.centerX + side / 2).round().clamp(left + 1, image.width);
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

  Future<void> _closeResult() async {
    final path = _capturedImagePath;
    if (!mounted) return;
    final candidates = _matchResult?['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final savedKeys = <String>{};
      for (final candidate in candidates.whereType<Map>()) {
        final personData = Map<String, dynamic>.from(
          candidate['personData'] as Map? ?? {},
        );
        // Prefer the stable backend person ID. For older responses without
        // an ID, use the complete person data so identical records collapse
        // to one Home entry while different values remain separate entries.
        final personId = candidate['personId'] ?? personData['personId'];
        final key = personId?.toString() ?? jsonEncode(personData);
        if (!savedKeys.add(key)) continue;
        widget.onScanComplete?.call({
          'personData': personData,
          'scannedAt': DateTime.now().toIso8601String(),
          'imagePath': path,
        });
      }
    }
    setState(() {
      _matchResult = null;
      _scanning = false;
      _capturedImagePath = null;
      _capturedImageBytes = null;
      _capturedFaceBytes = const [];
    });
  }

  void _onCameraFrame(CameraImage frame) {
    if (!_scanning) return;
    final index = _frameIndex++;
    // Worker 1: admit only 0,3,6,... and keep at most the newest admitted
    // frame. RetinaFace never receives indexes 1,2,4,5,... and never builds
    // an unbounded queue behind a slow inference call.
    if (index % _frameStride != 0) return;
    _pendingFrame = _IndexedCameraFrame(frame, index);
    final wake = _frameWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _runRetinaFaceWorker() async {
    while (mounted) {
      if (!_scanning) {
        _frameWake = Completer<void>();
        await _frameWake!.future;
        continue;
      }
      while (_scanning && _pendingFrame == null) {
        _frameWake = Completer<void>();
        await _frameWake!.future;
      }
      if (!mounted) return;
      final item = _pendingFrame;
      _pendingFrame = null;
      if (!_scanning || item == null) continue;
      await _processCameraFrame(item.frame, item.index);
    }
  }

  Future<void> _processCameraFrame(CameraImage frame, int frameIndex) async {
    try {
      final timer = Stopwatch()..start();
      final image = await CameraFrameConverter.convert(
        frame,
        sensorOrientation: _controller!.description.sensorOrientation,
      );
      final faces = await _faceDetector.detect(image);
      if (!mounted || !_scanning) return;
      _frameWidth = image.width;
      _frameHeight = image.height;
      final rearCamera = _controller!.description.lensDirection ==
          CameraLensDirection.back;
      debugPrint('[FaceTrack] index=$frameIndex '
          'elapsed_ms=${timer.elapsedMilliseconds} faces=${faces.length}');
      for (var index = 0; index < faces.length; index++) {
        final face = faces[index];
        debugPrint('[FaceQualification] face=$index '
            'confidence=${face.confidence.toStringAsFixed(3)} '
            'box=${face.left.toStringAsFixed(1)},${face.top.toStringAsFixed(1)},'
            '${face.right.toStringAsFixed(1)},${face.bottom.toStringAsFixed(1)} '
            'frame=${image.width}x${image.height} '
            'size=${math.max(face.width / math.max(image.width, 1), face.height / math.max(image.height, 1)).toStringAsFixed(3)} '
            'aspect=${(face.width / math.max(face.height, 1)).toStringAsFixed(3)} '
            'reason=${_faceQualificationReason(face, image.width, image.height, rearCamera: rearCamera)}');
      }

      // Move/resize the square first. An empty list removes it.
      // Worker 2: publish only the newest RetinaFace result to the overlay.
      // This is deliberately separate from inference so painting never blocks
      // the RetinaFace worker. The box uses the returned rectangle, therefore
      // it changes position and size on every admitted frame.
      scheduleMicrotask(() {
        if (mounted && _scanning) _faces.value = faces;
      });

      // Send on the first green detection. Not awaited: tracking continues
      // while the request is in flight.
      if (_matching) return;
      final qualified = faces
          .where((face) => _isQualifiedFace(
                face,
                image.width,
                image.height,
                rearCamera: rearCamera,
              ))
          .toList(growable: false);
      if (qualified.isNotEmpty) {
        unawaited(_captureCandidates(qualified, image));
      }
    } catch (error) {
      debugPrint('RetinaFace frame processing failed: $error');
    }
  }

  @override
  void dispose() {
    _scanning = false;
    _pendingFrame = null;
    _frameWake?.complete();
    _stopStream().ignore();
    _faceDetector.dispose();
    _controller?.dispose();
    _faces.dispose();
    if (_capturedImagePath != null) File(_capturedImagePath!).delete().ignore();
    _capturedImageBytes = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (controller?.value.isInitialized == true) ...[
            Positioned.fill(child: _buildFullScreenPreview(controller!)),
            if (_scanning)
              Positioned.fill(
                child: ValueListenableBuilder<List<FaceDetection>>(
                  valueListenable: _faces,
                  builder: (context, faces, _) => _FaceBoxOverlay(
                    faces: faces,
                    imageWidth: _frameWidth,
                    imageHeight: _frameHeight,
                    rearCamera: controller.description.lensDirection ==
                        CameraLensDirection.back,
                    // CameraPreview already mirrors the front camera. Applying
                    // another horizontal mirror here reverses tracking.
                    mirror: false,
                  ),
                ),
              ),
          ] else if (_error != null)
            Center(
              child: Text(
                _error!,
                style: const TextStyle(color: Colors.white, fontSize: 16),
                textAlign: TextAlign.center,
              ),
            )
          else if (_loading)
            const Center(child: CircularProgressIndicator()),
          SafeArea(
            child: Stack(
              children: [
                Positioned(
                  top: 16,
                  right: 20,
                  child: _CameraControl(
                    assetPath: 'assets/icons/X Cancel icon .svg',
                    onTap: () => Navigator.of(context).pop(),
                    size: 40,
                    iconSize: 20,
                  ),
                ),
                Positioned(
                  left: 24,
                  bottom: 76,
                  child: _CameraControl(
                    assetPath: 'assets/icons/Flip camera icon .svg',
                    onTap: _switchCamera,
                    size: 44,
                    iconSize: 20,
                  ),
                ),
                Positioned(
                  right: 24,
                  bottom: 76,
                  child: _CameraControl(
                    assetPath: controller?.value.flashMode == FlashMode.off
                        ? 'assets/icons/Flash off icon.svg'
                        : 'assets/icons/Flash on icon .svg',
                    onTap: _toggleFlash,
                    size: 44,
                    iconSize: 20,
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 49,
                  child: Column(
                    children: [
                      GestureDetector(
                        onTap: _startFaceScan,
                        child: Container(
                          width: 60,
                          height: 60,
                          decoration: const BoxDecoration(
                            color: Color(0xFF459EF2),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: _scanning
                              ? const Icon(Icons.radar,
                                  color: Colors.white, size: 30)
                              : SizedBox(
                                  width: 24,
                                  height: 24,
                                  child: SvgPicture.asset(
                                      'assets/icons/Tap finger .svg'),
                                ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _scanning ? 'Scanning...' : 'Tap to Scan',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 15),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (_matchResult != null)
            _MatchResultPanel(
              result: _matchResult!,
              imagePath: _capturedImagePath,
              imageBytes: _capturedImageBytes,
              faceBytes: _capturedFaceBytes,
              onClose: _closeResult,
            ),
        ],
      ),
    );
  }

  Widget _buildFullScreenPreview(CameraController controller) {
    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final rawAspect = controller.value.aspectRatio;
          final isPortrait = constraints.maxHeight > constraints.maxWidth;
          final previewAspect = isPortrait ? 1 / rawAspect : rawAspect;
          const baseExtent = 1000.0;
          final previewWidth =
              previewAspect >= 1 ? baseExtent * previewAspect : baseExtent;
          final previewHeight =
              previewAspect >= 1 ? baseExtent : baseExtent / previewAspect;

          return ClipRect(
            child: FittedBox(
              // Fill the entire screen. Contain creates dark letterbox regions
              // above and below the camera preview on portrait devices.
              fit: BoxFit.cover,
              alignment: Alignment.center,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: previewWidth,
                height: previewHeight,
                child: CameraPreview(controller),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _MatchResultPanel extends StatefulWidget {
  const _MatchResultPanel(
      {required this.result,
      required this.imagePath,
      required this.imageBytes,
      required this.faceBytes,
      required this.onClose});
  final Map<String, dynamic> result;
  final String? imagePath;
  final Uint8List? imageBytes;
  final List<Uint8List> faceBytes;
  final VoidCallback onClose;

  @override
  State<_MatchResultPanel> createState() => _MatchResultPanelState();
}

class _MatchResultPanelState extends State<_MatchResultPanel>
    with SingleTickerProviderStateMixin {
  // Small thumbnail size used for the person's photo.
  static const double _photoWidth = 108;
  static const double _photoHeight = 125;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  )..forward();

  Future<void> _close() async {
    await _controller.reverse();
    if (mounted) widget.onClose();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Small rounded photo. Aligned to the top so the face stays visible when
  /// the full camera frame is cropped by BoxFit.cover.
  Widget _photoThumbnail() {
    return Align(
      alignment: Alignment.center,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: _photoWidth,
          height: _photoHeight,
          child: widget.imageBytes != null
              ? Image.memory(
                  widget.imageBytes!,
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                )
              : Image.file(
                  File(widget.imagePath!),
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                ),
        ),
      ),
    );
  }

  Widget _photoThumbnailBytes(Uint8List bytes) {
    return Align(
      alignment: Alignment.center,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: _photoWidth,
          height: _photoHeight,
          child: Image.memory(
            bytes,
            fit: BoxFit.cover,
            alignment: Alignment.topCenter,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidates = widget.result['candidates'] is List
        ? (widget.result['candidates'] as List).whereType<Map>().toList()
        : <Map>[];
    return Positioned(
      top: MediaQuery.sizeOf(context).height * 0.15,
      left: 0,
      right: 0,
      bottom: 0,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) => FractionalTranslation(
          translation:
              Offset(0, 1 - Curves.easeOutCubic.transform(_controller.value)),
          child: child,
        ),
        child: Container(
          decoration: const BoxDecoration(
            color: Color(0xFF20242A),
            borderRadius: BorderRadius.vertical(top: Radius.circular(48)),
          ),
          clipBehavior: Clip.antiAlias,
          padding: const EdgeInsets.fromLTRB(32, 16, 20, 32),
          child: Column(children: [
            Align(
              alignment: Alignment.topRight,
              child: SizedBox(
                width: 40,
                height: 40,
                child: OutlinedButton(
                  onPressed: _close,
                  style: OutlinedButton.styleFrom(
                    shape: const CircleBorder(),
                    side:
                        const BorderSide(color: Color(0xFF3A3F46), width: 1.5),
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
            const SizedBox(height: 18),
            if (candidates.isEmpty &&
                (widget.imagePath != null || widget.imageBytes != null))
              Transform.translate(
                offset: const Offset(0, -26),
                child: _photoThumbnail(),
              ),
            if (candidates.isEmpty)
              Expanded(
                  child: Column(children: [
                Text('Date: ${_scanDate()}',
                    style:
                        const TextStyle(color: Colors.blueAccent, fontSize: 16)),
                const SizedBox(height: 80),
                const Text('Unknown',
                    style: TextStyle(color: Colors.blueAccent, fontSize: 20)),
              ]))
              else
              Expanded(
                child: ListView(
                  padding: EdgeInsets.zero,
                  children: candidates.toList().asMap().entries.map((entry) {
                    final index = entry.key;
                    final candidate = entry.value;
                    final person = Map<String, dynamic>.from(
                        candidate['personData'] as Map? ?? {});
                    return Transform.translate(
                      offset: const Offset(0, -30),
                      child: _candidate(
                        person,
                        faceBytes: index < widget.faceBytes.length
                            ? widget.faceBytes[index]
                            : null,
                      ),
                    );
                  }).toList(),
                ),
              ),
          ]),
        ),
      ),
    );
  }

  String _scanDate() {
    final now = DateTime.now();
    return '${now.day.toString().padLeft(2, '0')}.${now.month.toString().padLeft(2, '0')}.${(now.year % 100).toString().padLeft(2, '0')} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  }

  Widget _candidate(Map<String, dynamic> person, {Uint8List? faceBytes}) {
    final scannedAt = _scanDate();
    final status = '${person['status'] ?? ''}'.trim().isEmpty
        ? '0'
        : '${person['status']}'.trim();
    final normalized = status.toLowerCase();
    final statusColor = (normalized == 'wanted' || normalized == 'arrest')
        ? Colors.red
        : normalized == 'missed'
            ? Colors.yellow
            : Colors.white;
    String value(List<String> keys) =>
        keys.map((key) => person[key]).where((v) => v != null).join();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (faceBytes != null)
        _photoThumbnailBytes(faceBytes)
      else if (widget.imagePath != null || widget.imageBytes != null)
        _photoThumbnail(),
      const SizedBox(height: 12),
      Center(
          child: Text('Date: $scannedAt',
              style: const TextStyle(color: Colors.blueAccent, fontSize: 16))),
      const SizedBox(height: 34),
      _line('Name', value(['name', 'firstName'])),
      _line('Middle name', value(['middleName'])),
      _line('Last name', value(['lastName', 'surname'])),
      _line('ID number', value(['idNumber', 'nationalId', 'id'])),
      _line('Age', value(['age'])),
      _line('Gender', value(['gender'])),
      _line('Address', value(['address'])),
      _line('Other one', value(['otherOne'])),
      _line('Other two', value(['otherTwo'])),
      _lineWithColor('Status', status, statusColor),
    ]);
  }

  Widget _line(String label, String text) => Padding(
        padding: text.trim().isEmpty
            ? EdgeInsets.zero
            : const EdgeInsets.only(bottom: 10),
        child: text.trim().isEmpty
            ? const SizedBox.shrink()
            : Text.rich(TextSpan(children: [
                TextSpan(
                    text: '$label: ',
                    style: const TextStyle(
                        color: Colors.blueAccent, fontSize: 16)),
                TextSpan(
                    text: text,
                    style: const TextStyle(color: Colors.white, fontSize: 16))
              ])),
      );

  Widget _lineWithColor(String label, String text, Color valueColor) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text.rich(TextSpan(children: [
          TextSpan(
              text: '$label: ',
              style: const TextStyle(color: Colors.blueAccent, fontSize: 16)),
          TextSpan(
              text: text, style: TextStyle(color: valueColor, fontSize: 16)),
        ])),
      );
}

/// One square per face. It glides to each new position and size, so it grows
/// when the face comes near and shrinks when the face moves away.
class _FaceBoxOverlay extends StatelessWidget {
  const _FaceBoxOverlay({
    required this.faces,
    required this.imageWidth,
    required this.imageHeight,
    required this.mirror,
    required this.rearCamera,
  });

  final List<FaceDetection> faces;
  final int imageWidth;
  final int imageHeight;
  final bool mirror;
  final bool rearCamera;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (imageWidth <= 1 || imageHeight <= 1) {
            return const SizedBox.shrink();
          }
          // The preview uses BoxFit.cover, so use the same transform.
          final scale = math.max(constraints.maxWidth / imageWidth,
              constraints.maxHeight / imageHeight);
          final offsetX = (constraints.maxWidth - imageWidth * scale) / 2;
          final offsetY = (constraints.maxHeight - imageHeight * scale) / 2;

          return Stack(
            children: [
              for (var i = 0; i < faces.length; i++)
                _box(faces[i], i, scale, offsetX, offsetY,
                    constraints.maxWidth, constraints.maxHeight),
            ],
          );
        },
      ),
    );
  }

  Widget _box(FaceDetection face, int index, double scale, double offsetX,
      double offsetY, double viewWidth, double viewHeight) {
    // Production camera overlays use the visible face rectangle, not the raw
    // decoder box. Raw boxes may extend far outside the frame and create huge
    // overlays. Add a small margin, then clamp the result to the viewport.
    final faceWidth = math.max(face.right - face.left, 1.0);
    final faceHeight = math.max(face.bottom - face.top, 1.0);
    final eyeDistance = math.sqrt(
      math.pow(face.landmarks.rightEye.x - face.landmarks.leftEye.x, 2) +
          math.pow(face.landmarks.rightEye.y - face.landmarks.leftEye.y, 2),
    );
    // RetinaFace boxes can include extra head/background pixels. Phone
    // camera overlays use facial geometry as the tracking box; inter-eye
    // distance is stable and naturally becomes smaller/larger with distance.
    // The detector box remains an upper bound so the frame stays on the face.
    final landmarkSide = eyeDistance > 1 ? eyeDistance * 3.2 : double.infinity;
    final trackedFaceSide = math.min(math.max(faceWidth, faceHeight), landmarkSide);
    final margin = trackedFaceSide * 0.03;
    final maxSide = math.min(viewWidth, viewHeight) * 0.85;
    final side = ((trackedFaceSide + margin * 2) * scale)
        .clamp(1.0, maxSide)
        .toDouble();
    final rawCenterX = offsetX + (face.left + face.right) / 2 * scale;
    final rawCenterY = offsetY + (face.top + face.bottom) / 2 * scale;
    final centerX = rawCenterX.clamp(side / 2, viewWidth - side / 2).toDouble();
    final centerY = rawCenterY.clamp(side / 2, viewHeight - side / 2).toDouble();
    final x = mirror ? viewWidth - centerX : centerX;
    final green = _isQualifiedFace(face, imageWidth, imageHeight,
        rearCamera: rearCamera);

    return AnimatedPositioned(
      key: ValueKey(index),
      duration: _boxGlide,
      curve: Curves.linear,
      left: x - side / 2,
      top: centerY - side / 2,
      width: side,
      height: side,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: green ? const Color(0xFF20F22C) : Colors.white,
            width: 4,
          ),
        ),
      ),
    );
  }
}

bool _isQualifiedFace(FaceDetection face, int frameWidth, int frameHeight,
    {required bool rearCamera}) {
  return _faceQualificationReason(face, frameWidth, frameHeight,
          rearCamera: rearCamera) ==
      'GREEN';
}

String _faceQualificationReason(
    FaceDetection face, int frameWidth, int frameHeight,
    {required bool rearCamera}) {
  const edgeMargin = 0.01;
  const minAspect = 0.50;
  const maxAspect = 1.30;
  const maxOffCenter = 0.55;
  const maxOverhang = 1.15;
  // The selfie camera follows Wrytte's fixed 640x640 RetinaFace distance
  // classification. The rear camera keeps its own frame-relative thresholds.
  final size = rearCamera
      ? math.max(
          face.width / math.max(frameWidth, 1),
          face.height / math.max(frameHeight, 1),
        )
      : math.max(face.width / 640.0, face.height / 640.0);
  final farLimit = rearCamera ? 0.18 : 0.34;
  final closeLimit = rearCamera ? 0.80 : 0.72;
  if (size < farLimit) return 'FAR';
  if (size > closeLimit) return 'TOO_CLOSE';
  if (face.confidence < 0.83) return 'LOW_CONFIDENCE';

  final aspect = face.width / math.max(face.height, 1.0);
  if (aspect < minAspect || aspect > maxAspect) return 'ASPECT_RATIO';
  final centerX = face.centerX / math.max(frameWidth, 1);
  final centerY = face.centerY / math.max(frameHeight, 1);
  if ((centerX - 0.5).abs() > maxOffCenter * 0.5 ||
      (centerY - 0.5).abs() > maxOffCenter * 0.5) return 'OFF_CENTER';
  if (face.left < -frameWidth * (maxOverhang - 1) ||
      face.top < -frameHeight * (maxOverhang - 1) ||
      face.right > frameWidth * maxOverhang ||
      face.bottom > frameHeight * maxOverhang) return 'OVERHANG';

  // The detector coordinates are in the source-frame pixel space. Require
  // the detected face rectangle to be at least 90% visible in that frame.
  // Use RetinaFace's unclipped rectangle when available. The public rectangle
  // is clamped to the frame, which would incorrectly make a half face at the
  // edge appear 100% visible.
  final rawLeft = face.rawLeft ?? face.left;
  final rawTop = face.rawTop ?? face.top;
  final rawRight = face.rawRight ?? face.right;
  final rawBottom = face.rawBottom ?? face.bottom;
  final rawWidth = math.max(rawRight - rawLeft, 1.0);
  final rawHeight = math.max(rawBottom - rawTop, 1.0);
  final visibleWidth = math.max(
      0.0, math.min(rawRight, frameWidth.toDouble()) - math.max(rawLeft, 0.0));
  final visibleHeight = math.max(
      0.0, math.min(rawBottom, frameHeight.toDouble()) - math.max(rawTop, 0.0));
  final visible = (visibleWidth * visibleHeight) / (rawWidth * rawHeight);
  if (visible < 0.90) return 'VISIBILITY';
  if (!(rawLeft >= frameWidth * edgeMargin &&
      rawTop >= frameHeight * edgeMargin &&
      rawRight <= frameWidth * (1 - edgeMargin) &&
      rawBottom <= frameHeight * (1 - edgeMargin))) return 'FRAME_EDGE';
  final validLandmarks = _validLandmarkCount(face, frameWidth, frameHeight);
  if (validLandmarks < (rearCamera ? 4 : 5)) {
    return 'LANDMARKS';
  }
  if (!rearCamera) {
    final landmarks = face.landmarks;
    final validGeometry = landmarks.leftEye.y < landmarks.nose.y &&
        landmarks.rightEye.y < landmarks.nose.y &&
        landmarks.leftMouth.y > landmarks.nose.y &&
        landmarks.rightMouth.y > landmarks.nose.y;
    if (!validGeometry) return 'LANDMARK_GEOMETRY';
  }
  return 'GREEN';
}

int _validLandmarkCount(FaceDetection face, int frameWidth, int frameHeight) {
  final points = <math.Point<double>>[
    face.landmarks.leftEye,
    face.landmarks.rightEye,
    face.landmarks.nose,
    face.landmarks.leftMouth,
    face.landmarks.rightMouth,
  ];
  final left = face.rawLeft ?? face.left;
  final top = face.rawTop ?? face.top;
  final right = face.rawRight ?? face.right;
  final bottom = face.rawBottom ?? face.bottom;
  return points.where((point) {
    final finite = point.x.isFinite && point.y.isFinite;
    return finite &&
        point.x >= left &&
        point.x <= right &&
        point.y >= top &&
        point.y <= bottom &&
        point.x >= 0 &&
        point.x <= frameWidth &&
        point.y >= 0 &&
        point.y <= frameHeight;
  }).length;
}

class _CameraControl extends StatelessWidget {
  const _CameraControl({
    required this.assetPath,
    required this.onTap,
    this.size = 64,
    this.iconSize = 24,
  });

  final String assetPath;
  final VoidCallback onTap;
  final double size;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: Color(0xFF202630),
          shape: BoxShape.circle,
        ),
        child: SizedBox(
          width: iconSize,
          height: iconSize,
          child: SvgPicture.asset(assetPath),
        ),
      ),
    );
  }
}
