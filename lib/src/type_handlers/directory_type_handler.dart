import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../alfred_exception.dart';
import '../body_parser/http_body.dart';
import '../extensions/request_helpers.dart';
import '../extensions/response_helpers.dart';
import 'type_handler.dart';

TypeHandler get directoryTypeHandler =>
    TypeHandler<Directory>((req, res, Directory directory) async {
      try {
        await _handleDirectory(req, res, directory);
      } on FileSystemException {
        throw AlfredException(500, 'Directory operation failed');
      }
    });

Future<void> _handleDirectory(
    HttpRequest req, HttpResponse res, Directory directory) async {
  final reading = req.method == 'GET' || req.method == 'HEAD';
  final uploading = req.method == 'POST' || req.method == 'PUT';
  final deleting = req.method == 'DELETE';
  if (!reading && !uploading && !deleting) return;

  final parts = _mountedPath(req, requireWildcard: !uploading);
  final root = directory.absolute;
  final rootType = await FileSystemEntity.type(root.path);
  if (rootType != FileSystemEntityType.directory &&
      rootType != FileSystemEntityType.notFound) {
    if (uploading) throw AlfredException(404, 'Directory not found');
    return;
  }

  final boundary = _DirectoryBoundary(rootType == FileSystemEntityType.directory
      ? await root.resolveSymbolicLinks()
      : p.normalize(root.path));

  if (reading) {
    if (rootType == FileSystemEntityType.notFound) return;
    final target = await boundary.resolve(parts);
    if (parts.isNotEmpty &&
        target.type == FileSystemEntityType.file &&
        !req.uri.path.endsWith('/')) {
      await _respondWithFile(res, File(target.path),
          headerOnly: req.method == 'HEAD');
      return;
    }
    if (target.type == FileSystemEntityType.directory) {
      for (final index in const ['index.html', 'index.htm']) {
        final candidate = await boundary.resolve([...parts, index]);
        if (candidate.type == FileSystemEntityType.file) {
          await _respondWithFile(res, File(candidate.path),
              headerOnly: req.method == 'HEAD');
          return;
        }
      }
    }
    return;
  }

  if (uploading) {
    final body = await req.body;
    final data = body is Map ? body['file'] : null;
    if (data is! HttpBodyFileUpload) return;

    final content = data.content;
    final List<int> bytes;
    if (content is List<int>) {
      bytes = content;
    } else if (content is String) {
      bytes = utf8.encode(content);
    } else {
      throw AlfredException(400, 'Invalid uploaded file');
    }

    // Validate the entire destination before creating any directories.
    final destination = await boundary
        .resolve([...parts, data.filename], requireParentDirectories: true);
    if (destination.type != FileSystemEntityType.notFound &&
        destination.type != FileSystemEntityType.file) {
      throw AlfredException(404, 'File not found');
    }
    final file = File(destination.path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);

    final requestPath = req.requestedUri.pathSegments.toList();
    if (requestPath.isNotEmpty && requestPath.last.isEmpty) {
      requestPath.removeLast();
    }
    final requestUri = req.requestedUri;
    final publicPath = Uri(
      scheme: requestUri.scheme,
      host: requestUri.host,
      port: requestUri.hasPort ? requestUri.port : null,
      pathSegments: [...requestPath, data.filename],
    );
    await res.json({'path': publicPath.toString()});
    return;
  }

  if (parts.isNotEmpty && !req.uri.path.endsWith('/')) {
    final target = await boundary.resolve(parts);
    if (target.type == FileSystemEntityType.file) {
      await File(target.path).delete();
      await res.json({'success': 'true'});
      return;
    }
  }
  res.statusCode = HttpStatus.notFound;
  await res.json({'error': 'file not found'});
}

List<String> _mountedPath(HttpRequest req, {required bool requireWildcard}) {
  final mount = req.route.split('/').where((part) => part.isNotEmpty).toList();
  final wildcard =
      mount.indexWhere((part) => !part.startsWith(':') && part.contains('*'));
  if (wildcard == -1) {
    if (!requireWildcard) return const [];
    throw AlfredException(500, 'Directory route requires a wildcard');
  }

  // Count the matched mount's segments, not the characters in its route
  // pattern. URI path segments are already decoded exactly once.
  final path = req.uri.pathSegments;
  if (path.length < wildcard) _forbidden();
  final parts = path.skip(wildcard).toList();

  // Keep literal prefixes on filtered mounts compatible with existing routes.
  final pattern = mount[wildcard];
  final prefix =
      Uri.decodeComponent(pattern.substring(0, pattern.indexOf('*')));
  if (prefix.isNotEmpty) {
    if (parts.isEmpty ||
        !parts.first.toLowerCase().startsWith(prefix.toLowerCase())) {
      _forbidden();
    }
    final remainder = parts.first.substring(prefix.length);
    if (remainder.isEmpty) {
      parts.removeAt(0);
    } else {
      parts[0] = remainder;
    }
  }
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

Never _forbidden() =>
    throw AlfredException(HttpStatus.forbidden, '403 forbidden');

class _ResolvedPath {
  final String path;
  final FileSystemEntityType type;

  const _ResolvedPath(this.path, this.type);
}

/// The configured root is trusted. Request-selected links below it are not.
/// Use a private directory, not a tree writable by other OS users: the Dart
/// filesystem APIs do not make the checks and the subsequent I/O atomic.
class _DirectoryBoundary {
  final String root;

  _DirectoryBoundary(this.root);

  static final _control = RegExp(r'[\x00-\x1f\x7f]');
  static final _windowsSpecial = RegExp(r'[<>:"|?*]');
  static final _windowsDevice = RegExp(
      r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³]) *(\.|$)',
      caseSensitive: false);

  Future<_ResolvedPath> resolve(List<String> parts,
      {bool requireParentDirectories = false}) async {
    for (final part in parts) {
      if (part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.contains('/') ||
          part.contains(r'\') ||
          _control.hasMatch(part) ||
          (Platform.isWindows &&
              (_windowsSpecial.hasMatch(part) ||
                  _windowsDevice.hasMatch(part) ||
                  part.endsWith('.') ||
                  part.endsWith(' ')))) {
        _forbidden();
      }
    }

    var current = root;
    var type = await FileSystemEntity.type(root);
    for (var i = 0; i < parts.length; i++) {
      current = p.join(current, parts[i]);
      if (!p.isWithin(root, current)) _forbidden();
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.directory) {
        if (requireParentDirectories) {
          throw AlfredException(404, 'Directory not found');
        }
        return _ResolvedPath(current, FileSystemEntityType.notFound);
      }

      type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.link) _forbidden();
      if (type != FileSystemEntityType.notFound) {
        final canonical = await File(current).resolveSymbolicLinks();
        if (!p.isWithin(root, canonical)) _forbidden();
        current = canonical;
      }
    }
    return _ResolvedPath(current, type);
  }
}

Future<void> _respondWithFile(HttpResponse res, File file,
    {required bool headerOnly}) async {
  res.setContentTypeFromFile(file);
  if (!headerOnly) await res.addStream(file.openRead());
  await res.close();
}
