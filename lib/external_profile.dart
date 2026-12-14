import 'dart:io';

Uri chatCompletionsUri(String url) {
  const suffix = '/chat/completions';
  final uri = Uri.parse(url);
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return uri.replace(path: path.endsWith(suffix) ? path : '$path$suffix');
}

class ExternalProfile {
  const ExternalProfile({this.id = '', required this.name, required this.url, this.apiKey = '', required this.model});

  final String id;
  final String name;
  final String url;
  final String apiKey;
  final String model;

  /// для согласия и возобновления важен фактический адрес запроса
  String get endpoint => chatCompletionsUri(url).toString();

  bool get valid => name.trim().isNotEmpty && model.trim().isNotEmpty && validUrl(url);

  bool get insecure {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.isScheme('http') &&
        uri.host != 'localhost' &&
        InternetAddress.tryParse(uri.host)?.isLoopback != true;
  }

  static bool validUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.isScheme('http') || uri.isScheme('https')) &&
        uri.host.isNotEmpty &&
        uri.port > 0 &&
        uri.port <= 65535 &&
        !uri.hasFragment &&
        uri.userInfo.isEmpty &&
        !url.contains(RegExp(r'[\s\\]'));
  }

  ExternalProfile copyWith({String? id, String? name, String? url, String? apiKey, String? model}) => ExternalProfile(
    id: id ?? this.id,
    name: name ?? this.name,
    url: url ?? this.url,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
  );

  static ExternalProfile? fromJson(Object? data) {
    if (data
        case {
          'id': final String id,
          'name': final String name,
          'url': final String url,
          'model': final String model,
          'apiKey': final String apiKey,
        }
        when id.isNotEmpty) {
      final profile = ExternalProfile(id: id, name: name, url: url, model: model, apiKey: apiKey);
      return profile.valid ? profile : null;
    }
    return null;
  }

  Map<String, String> toJson() => {'id': id, 'name': name, 'url': url, 'model': model, 'apiKey': apiKey};
}
