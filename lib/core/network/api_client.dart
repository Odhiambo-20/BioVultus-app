import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'api_config.dart';

class ApiException implements Exception {
  const ApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'ApiException($statusCode): $message';
}

class ApiClient {
  ApiClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Future<Map<String, dynamic>> getHealth() async {
    final response = await _get('/api/health');
    return _decodeObject(response);
  }

  Future<Map<String, dynamic>> matchFace(List<double> embedding) async {
    if (embedding.length != 512) {
      throw const ApiException('Face embedding must contain exactly 512 values.');
    }

    final uri = Uri.parse('${ApiConfig.baseUrl}/api/biometric/face-match');
    try {
      final response = await _client
          .post(
            uri,
            headers: const {
              'Accept': 'application/json',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(<String, Object>{'embedding': embedding}),
          )
          .timeout(ApiConfig.connectTimeout + ApiConfig.receiveTimeout);
      return _decodeObject(response);
    } on TimeoutException {
      throw const ApiException('The face-match request timed out.');
    } on ApiException {
      rethrow;
    } on Exception catch (error) {
      throw ApiException('Unable to reach the face-match service: $error');
    }
  }

  Future<Map<String, dynamic>> matchFaceImage(String imagePath, {String? landmarks}) async {
    final request = http.MultipartRequest('POST', Uri.parse('${ApiConfig.baseUrl}/api/biometric/face-match-image'))
      ..headers['Accept'] = 'application/json';
    request.files.add(await http.MultipartFile.fromPath('image', imagePath));
    if (landmarks != null) request.fields['landmarks'] = landmarks;
    final streamed = await request.send().timeout(ApiConfig.connectTimeout + ApiConfig.receiveTimeout);
    return _decodeObject(await http.Response.fromStream(streamed));
  }

  Future<Map<String, dynamic>> matchFaceImageBytes(Uint8List bytes,
      {String filename = 'face.png', String? landmarks}) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/api/biometric/face-match-image'),
    )..headers['Accept'] = 'application/json';
    request.files.add(http.MultipartFile.fromBytes(
      'image',
      bytes,
      filename: filename,
    ));
    if (landmarks != null) request.fields['landmarks'] = landmarks;
    final streamed = await request.send().timeout(
      ApiConfig.connectTimeout + ApiConfig.receiveTimeout,
    );
    return _decodeObject(await http.Response.fromStream(streamed));
  }

  Future<List<Map<String, dynamic>>> matchFaceImages(
    String imagePath,
    List<String> landmarks,
  ) async {
    if (landmarks.isEmpty) return const [];
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/api/biometric/face-match-images'),
    )..headers['Accept'] = 'application/json';
    for (final faceLandmarks in landmarks) {
      request.files.add(await http.MultipartFile.fromPath('images', imagePath));
    }
    request.fields['landmarks'] = jsonEncode(landmarks);
    final streamed = await request.send().timeout(
      ApiConfig.connectTimeout + ApiConfig.receiveTimeout,
    );
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException('The server returned an error.', statusCode: response.statusCode);
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! List) throw const ApiException('Invalid batch match response.');
    return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
  }

  Future<List<Map<String, dynamic>>> matchFaceImageBytesBatch(
    List<Uint8List> images,
  ) async {
    if (images.isEmpty) return const [];
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/api/biometric/face-match-images'),
    )..headers['Accept'] = 'application/json';
    for (var index = 0; index < images.length; index++) {
      request.files.add(http.MultipartFile.fromBytes(
        'images',
        images[index],
        filename: 'face_$index.jpg',
      ));
    }
    final streamed = await request.send().timeout(
      ApiConfig.connectTimeout + ApiConfig.receiveTimeout,
    );
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException('The server returned an error.', statusCode: response.statusCode);
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! List) throw const ApiException('Invalid batch match response.');
    return decoded
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<String> uploadFacePipelineDebug({
    required Uint8List original,
    required Uint8List crop,
    required String landmarks,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/api/biometric/debug-face-pipeline'),
    )..headers['Accept'] = 'text/plain';
    request.files.add(http.MultipartFile.fromBytes('original', original, filename: 'original.jpg'));
    request.files.add(http.MultipartFile.fromBytes('crop', crop, filename: 'retinaface-crop.jpg'));
    request.fields['landmarks'] = landmarks;
    final response = await http.Response.fromStream(await request.send());
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException('Debug pipeline upload failed.', statusCode: response.statusCode);
    }
    return response.body;
  }

  Future<http.Response> _get(String path) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}$path');
    try {
      return await _client
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(ApiConfig.connectTimeout + ApiConfig.receiveTimeout);
    } on TimeoutException {
      throw const ApiException('The server request timed out.');
    } on Exception catch (error) {
      throw ApiException('Unable to reach the server: $error');
    }
  }

  Map<String, dynamic> _decodeObject(http.Response response) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(
        'The server returned an error.',
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const ApiException('The server returned an invalid response.');
    }
    return decoded;
  }

  void dispose() => _client.close();
}
