import 'dart:io';

import 'package:alfred/alfred.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import '../common.dart';

void main() {
  test('File date preconditions keep their 304 and 412 responses', () async {
    final fixture = Directory.systemTemp.createTempSync('alfred-file-date-');
    addTearDown(() => fixture.deleteSync(recursive: true));
    final file = File.fromUri(fixture.uri.resolve('example.txt'))
      ..writeAsStringSync('ordinary download')
      ..setLastModifiedSync(DateTime.utc(2024, 1, 2));
    final app = Alfred();
    app.get('/download', (_, __) => file);
    final port = await app.listenForTest();
    addTearDown(() => app.close(force: true));

    final url = Uri.http('127.0.0.1:$port', '/download');
    final cached = await http.get(url, headers: {
      HttpHeaders.ifModifiedSinceHeader:
          HttpDate.format(DateTime.utc(2024, 1, 3)),
    });
    expect(cached.statusCode, HttpStatus.notModified);
    expect(cached.bodyBytes, isEmpty);

    final stale = await http.get(url, headers: {
      HttpHeaders.ifUnmodifiedSinceHeader:
          HttpDate.format(DateTime.utc(2024, 1)),
    });
    expect(stale.statusCode, HttpStatus.preconditionFailed);
    expect(stale.bodyBytes, isEmpty);

    final invalid = await http.get(url, headers: {
      HttpHeaders.ifModifiedSinceHeader: 'not a date',
      HttpHeaders.ifUnmodifiedSinceHeader: 'not a date',
    });
    expect(invalid.statusCode, HttpStatus.ok);
    expect(invalid.body, 'ordinary download');
  });
}
