class ApiConfig {
  const ApiConfig._();

  /// Public HTTPS endpoint for the BioVultus Spring Boot API.
  static const String baseUrl = 'https://biovultus.wrytte.com/java-api';

  static const Duration connectTimeout = Duration(seconds: 10);
  static const Duration receiveTimeout = Duration(seconds: 20);
}
