import 'dart:convert';
import 'dart:io';

import 'package:alfred/alfred.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../common.dart';

void main() {
  late Directory fixture;
  late Directory public;
  late Alfred app;
  late int port;
  var directoryRequests = 0;
  var lastRawResponse = '';

  Uri uri(String path) => Uri.http('127.0.0.1:$port', path);
  File file(String name) => File(p.join(public.path, name));

  Future<http.Response> upload(String path, String filename,
      {String method = 'POST'}) async {
    final request = http.MultipartRequest(method, uri(path))
      ..files.add(http.MultipartFile.fromString('file', 'new content',
          filename: filename));
    return http.Response.fromStream(await request.send());
  }

  // Send the request target unchanged, without client URI normalization.
  Future<int> rawRequest(String method, String target) async {
    final socket = await Socket.connect('127.0.0.1', port);
    try {
      final uploading = method == 'POST' || method == 'PUT';
      final body = uploading
          ? '--test-boundary\r\n'
              'Content-Disposition: form-data; name="file"; filename="note.txt"\r\n'
              'Content-Type: text/plain\r\n\r\n'
              'new content\r\n--test-boundary--\r\n'
          : '';
      socket.write('$method $target HTTP/1.1\r\n'
          'Host: 127.0.0.1:$port\r\nConnection: close\r\n'
          '${uploading ? 'Content-Type: multipart/form-data; boundary=test-boundary\r\n' : ''}'
          'Content-Length: ${utf8.encode(body).length}\r\n\r\n$body');
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      lastRawResponse = response;
      return int.parse(response.split('\r\n').first.split(' ')[1]);
    } finally {
      socket.destroy();
    }
  }

  Map<String, String> snapshot() {
    final result = <String, String>{};
    for (final entity
        in fixture.listSync(recursive: true, followLinks: false)) {
      final name = p.relative(entity.path, from: fixture.path);
      if (entity is Link) {
        result[name] = 'link:${entity.targetSync()}';
      } else if (entity is File) {
        result[name] = 'file:${base64Encode(entity.readAsBytesSync())}';
      } else {
        result[name] = 'directory';
      }
    }
    return result;
  }

  setUp(() async {
    fixture = Directory.systemTemp.createTempSync('alfred-directory-test-');
    public = Directory(p.join(fixture.path, 'public'))..createSync();
    file('hello world.txt').writeAsStringSync('hello');
    file('price%20list.txt').writeAsStringSync('literal percent');
    file(p.join('nested', 'index.htm'))
      ..createSync(recursive: true)
      ..writeAsStringSync('index');
    directoryRequests = 0;
    app = Alfred();
    Directory serve(HttpRequest req, HttpResponse res) {
      directoryRequests++;
      return public;
    }

    app.get('/assets/*', serve);
    app.head('/assets/*', serve);
    app.get('/tenant/:name/assets/*', serve);
    app.post('/uploads/*', serve);
    app.post('/upload', serve);
    app.put('/uploads/*', serve);
    app.delete('/uploads/*', serve);
    port = await app.listenForTest();
  });

  tearDown(() async {
    await app.close(force: true);
    fixture.deleteSync(recursive: true);
  });

  test('GET and HEAD keep public file body, MIME type and HEAD semantics',
      () async {
    final resource = uri('/assets/hello world.txt');
    final get = await http.get(resource);
    final head = await http.head(resource);
    expect(get.statusCode, HttpStatus.ok);
    expect(get.body, 'hello');
    expect(get.headers['content-type'], startsWith('text/plain'));
    expect(head.statusCode, HttpStatus.ok);
    expect(head.headers['content-type'], get.headers['content-type']);
    expect(head.bodyBytes, isEmpty);
  });

  test('paths decode once and preserve literal percent in file names',
      () async {
    final result = await http.get(uri('/assets/price%20list.txt'));
    expect(result.statusCode, HttpStatus.ok);
    expect(result.body, 'literal percent');
  });

  test('parameterized mount and directory index resolution', () async {
    final resource =
        await http.get(uri('/tenant/a long tenant name/assets/nested/'));
    expect(resource.statusCode, HttpStatus.ok);
    expect(resource.body, 'index');
    file(p.join('nested', 'index.html')).writeAsStringSync('preferred');
    expect((await http.get(uri('/assets/nested'))).body, 'preferred');
  });

  test('missing resources keep the normal not-found handler', () async {
    final response = await http.get(uri('/assets/missing.txt'));
    expect(response.statusCode, HttpStatus.notFound);
    final root = await http.get(uri('/assets'));
    expect(root.statusCode, HttpStatus.notFound);
  });

  test('POST, PUT and DELETE are limited to their mounted destinations',
      () async {
    expect((await upload('/upload', 'top.txt')).statusCode, HttpStatus.ok);
    expect(file('top.txt').readAsStringSync(), 'new content');
    expect(
        (await upload('/uploads/new/folder', 'note.txt', method: 'PUT'))
            .statusCode,
        HttpStatus.ok);
    expect(file(p.join('new', 'folder', 'note.txt')).readAsStringSync(),
        'new content');
    expect((await http.delete(uri('/uploads/new/folder/note.txt'))).statusCode,
        HttpStatus.ok);
    expect(file(p.join('new', 'folder', 'note.txt')).existsSync(), isFalse);
    expect(
        (await http.delete(uri('/uploads'))).statusCode, HttpStatus.notFound);
    expect(public.existsSync(), isTrue);
  });

  test('does not treat a configured regular file as an upload directory',
      () async {
    app.post('/bad-config', (_, __) => Directory(file('hello world.txt').path));
    expect((await upload('/bad-config', 'note.txt')).statusCode,
        HttpStatus.notFound);
    expect(file('hello world.txt').readAsStringSync(), 'hello');
  });

  test('a missing configured root is created only for a legitimate upload',
      () async {
    final newRoot = Directory(p.join(fixture.path, 'fresh'));
    app.post('/fresh', (_, __) => newRoot);
    expect(newRoot.existsSync(), isFalse);
    expect((await upload('/fresh', 'note.txt')).statusCode, HttpStatus.ok);
    expect(File(p.join(newRoot.path, 'note.txt')).readAsStringSync(),
        'new content');
  });

  test('filtered wildcard mount only serves matching files', () async {
    app.get('/filtered/photo-*.txt', (_, __) => public);
    final match = await http.get(uri('/filtered/photo-hello world.txt'));
    expect(match.statusCode, HttpStatus.ok);
    expect(match.body, 'hello');
    expect((await http.get(uri('/filtered/photo-other.pdf'))).statusCode,
        HttpStatus.notFound);
  });

  test('upload rejects collisions with regular files and directories',
      () async {
    expect((await upload('/uploads/hello world.txt', 'child.txt')).statusCode,
        HttpStatus.notFound);
    expect(
        (await upload('/uploads', 'nested')).statusCode, HttpStatus.notFound);
    expect(file('hello world.txt').readAsStringSync(), 'hello');
    expect(file(p.join('nested', 'index.htm')).readAsStringSync(), 'index');
  });

  test('upload returns the destination URL with the filename encoded once',
      () async {
    final response = await upload('/uploads/new folder/', 'hello world.txt');
    expect(response.statusCode, HttpStatus.ok);
    final savedUrl =
        Uri.parse((jsonDecode(response.body) as Map)['path'] as String);
    expect(savedUrl.pathSegments, ['uploads', 'new folder', 'hello world.txt']);
    expect(savedUrl.hasQuery, isFalse);
  });

  final invalidComponents = <String, String>{
    'encoded slash': '%2F',
    'encoded backslash': '%5C',
    'NUL': '%00',
    'control character': '%1F',
    'DEL': '%7F',
    'empty interior component': '',
  };
  for (final entry in invalidComponents.entries) {
    for (final method in ['GET', 'HEAD', 'POST', 'PUT', 'DELETE']) {
      test('$method rejects ${entry.key} without filesystem changes', () async {
        File(p.join(fixture.path, 'sentinel.txt')).writeAsStringSync('outside');
        final before = snapshot();
        final count = directoryRequests;
        final mount =
            method == 'GET' || method == 'HEAD' ? 'assets' : 'uploads';
        expect(await rawRequest(method, '/$mount/${entry.value}/sentinel.txt'),
            HttpStatus.forbidden);
        expect(directoryRequests, count + 1,
            reason: 'The request must reach the Directory handler');
        expect(snapshot(), before);
      });
    }
  }

  for (final parent in ['..', '%2e%2e', '%2E%2E']) {
    for (final method in ['GET', 'HEAD', 'POST', 'PUT', 'DELETE']) {
      test(
          '$method keeps parent components inside the route boundary ($parent)',
          () async {
        File(p.join(fixture.path, 'sentinel.txt')).writeAsStringSync('outside');
        final before = snapshot();
        final mount =
            method == 'GET' || method == 'HEAD' ? 'assets' : 'uploads';
        // Dart may normalize dot segments before routing. Either the boundary
        // rejects the request or the normalized path misses this mount.
        expect(await rawRequest(method, '/$mount/$parent/sentinel.txt'),
            anyOf(HttpStatus.forbidden, HttpStatus.notFound));
        expect(snapshot(), before);
      });
    }
  }

  // Model the reported sibling-prefix boundary case entirely inside the
  // temporary fixture. The outside sentinel must never be served or changed.
  for (final siblingName in ['public-neighbour', 'public_backup']) {
    for (final encoded in ['%2e%2e%2f', '%2E%2E%2F']) {
      for (final method in ['GET', 'HEAD', 'DELETE']) {
        test(
            '$method blocks reported sibling-prefix path ($siblingName, $encoded)',
            () async {
          final sibling = Directory(p.join(fixture.path, siblingName))
            ..createSync();
          File(p.join(sibling.path, 'fixture.txt'))
              .writeAsStringSync('outside-private-sentinel');
          final before = snapshot();
          final count = directoryRequests;
          final mount = method == 'DELETE' ? 'uploads' : 'assets';
          expect(
              await rawRequest(
                  method, '/$mount/$encoded$siblingName%2Ffixture.txt'),
              HttpStatus.forbidden);
          expect(directoryRequests, count + 1,
              reason: 'The encoded request must reach the patched handler');
          expect(lastRawResponse, isNot(contains('outside-private-sentinel')));
          expect(snapshot(), before);
        });
      }
    }
    for (final method in ['POST', 'PUT']) {
      test('$method blocks sibling-prefix upload filenames ($siblingName)',
          () async {
        final sibling = Directory(p.join(fixture.path, siblingName))
          ..createSync();
        File(p.join(sibling.path, 'fixture.txt'))
            .writeAsStringSync('outside-private-sentinel');
        final before = snapshot();
        for (final name in ['fixture.txt', 'not-created.txt']) {
          final count = directoryRequests;
          expect(
              (await upload('/uploads', '../$siblingName/$name',
                      method: method))
                  .statusCode,
              HttpStatus.forbidden);
          expect(directoryRequests, count + 1);
          expect(snapshot(), before);
        }
      });
      test('$method blocks sibling-prefix upload directories ($siblingName)',
          () async {
        Directory(p.join(fixture.path, siblingName)).createSync();
        final before = snapshot();
        final count = directoryRequests;
        expect(
            await rawRequest(
                method, '/uploads/%2e%2e%2f$siblingName%2fnot-created'),
            HttpStatus.forbidden);
        expect(directoryRequests, count + 1);
        expect(snapshot(), before);
      });
    }
  }

  final invalidFilenames = <String, String>{
    'empty': '',
    'current directory': '.',
    'parent directory': '..',
    'slash': 'nested/note.txt',
    'backslash': r'nested\note.txt',
    'NUL': 'note\x00.txt',
    'control character': 'note\x1f.txt',
    'DEL': 'note\x7f.txt',
  };
  for (final entry in invalidFilenames.entries) {
    for (final method in ['POST', 'PUT']) {
      test('$method rejects ${entry.key} filename before creating parents',
          () async {
        File(p.join(fixture.path, 'sentinel.txt')).writeAsStringSync('outside');
        final before = snapshot();
        expect(
            (await upload('/uploads/not-created/child', entry.value,
                    method: method))
                .statusCode,
            HttpStatus.forbidden);
        expect(snapshot(), before);
      });
    }
  }

  test('invalid filename does not create a missing configured root', () async {
    final fresh = Directory(p.join(fixture.path, 'not-created'));
    app.post('/fresh-invalid', (_, __) => fresh);
    final before = snapshot();
    expect((await upload('/fresh-invalid', '..')).statusCode,
        HttpStatus.forbidden);
    expect(snapshot(), before);
  });

  test('linked parents and internal links are rejected without changes',
      () async {
    final sibling = Directory(p.join(fixture.path, 'public-neighbour'))
      ..createSync();
    File(p.join(sibling.path, 'sentinel.txt')).writeAsStringSync('outside');
    Link(p.join(public.path, 'outside')).createSync(sibling.path);
    Link(p.join(public.path, 'inside'))
        .createSync(p.join(public.path, 'nested'));
    final before = snapshot();
    for (final link in ['outside', 'inside']) {
      final name = link == 'outside' ? 'sentinel.txt' : 'index.htm';
      expect((await http.delete(uri('/uploads/$link/$name'))).statusCode,
          HttpStatus.forbidden);
      expect((await http.get(uri('/assets/$link/$name'))).statusCode,
          HttpStatus.forbidden);
      expect((await upload('/uploads/$link', 'note.txt')).statusCode,
          HttpStatus.forbidden);
    }
    expect(snapshot(), before);
  }, skip: Platform.isWindows ? 'Requires symlink privileges' : false);

  final windowsFilenames = [
    'CON',
    'nul.txt',
    'COM1',
    'LPT1.txt',
    'note:stream',
    'note.',
    'note ',
    'a<b',
    'a>b',
    'a|b',
    'a?b',
    'a*b'
  ];
  for (final name in windowsFilenames) {
    test('Windows rejects reserved filename $name', () async {
      final before = snapshot();
      for (final method in ['POST', 'PUT']) {
        expect(
            (await upload('/uploads/not-created', name, method: method))
                .statusCode,
            HttpStatus.forbidden);
      }
      expect(snapshot(), before);
    }, skip: !Platform.isWindows ? 'Windows filesystem rules' : false);
  }

  test('Windows keeps client-encoded quotes literal in upload filenames',
      () async {
    // package:http encodes quotes in multipart filename headers as %22.
    // The server must preserve that literal name, not decode it again.
    for (final method in ['POST', 'PUT']) {
      final response = await upload('/uploads', 'a"b', method: method);
      expect(response.statusCode, HttpStatus.ok);
      expect(file('a%22b').readAsStringSync(), 'new content');
      final saved =
          Uri.parse((jsonDecode(response.body) as Map)['path'] as String);
      expect(saved.pathSegments.last, 'a%22b');
    }
  },
      skip:
          !Platform.isWindows ? 'Windows filename encoding regression' : false);

  test('served trees reject descendant links for read, upload, and delete',
      () async {
    final sibling = Directory(p.join(fixture.path, 'public-neighbour'))
      ..createSync();
    final privateFixture = File(p.join(sibling.path, 'fixture.txt'))
      ..writeAsStringSync('outside');
    Link(p.join(public.path, 'shortcut')).createSync(sibling.path);
    Link(p.join(public.path, 'fixture.txt')).createSync(privateFixture.path);
    Link(p.join(public.path, 'nested', 'index.html'))
        .createSync(privateFixture.path);
    Link(p.join(public.path, 'dangling.txt'))
        .createSync(p.join(sibling.path, 'missing.txt'));

    expect((await http.get(uri('/assets/shortcut/fixture.txt'))).statusCode,
        HttpStatus.forbidden);
    expect((await http.head(uri('/assets/fixture.txt'))).statusCode,
        HttpStatus.forbidden);
    expect((await http.get(uri('/assets/nested'))).statusCode,
        HttpStatus.forbidden);
    expect((await upload('/uploads/shortcut', 'note.txt')).statusCode,
        HttpStatus.forbidden);
    expect((await upload('/uploads', 'fixture.txt', method: 'PUT')).statusCode,
        HttpStatus.forbidden);
    expect((await upload('/uploads', 'dangling.txt')).statusCode,
        HttpStatus.forbidden);
    expect((await http.delete(uri('/uploads/fixture.txt'))).statusCode,
        HttpStatus.forbidden);
    expect(privateFixture.readAsStringSync(), 'outside');
    expect(File(p.join(sibling.path, 'note.txt')).existsSync(), isFalse);
    expect(File(p.join(sibling.path, 'missing.txt')).existsSync(), isFalse);
    expect(Link(p.join(public.path, 'fixture.txt')).existsSync(), isTrue);
  },
      skip: Platform.isWindows
          ? 'Windows symlink creation needs extra privileges'
          : false);
}
