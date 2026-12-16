import 'dart:convert';

import 'package:Kelivo/core/services/remote/file_tunnel_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RelayPathCodec', () {
    test('keeps / and printable ASCII, percent-encodes space and non-ASCII', () {
      expect(
        RelayPathCodec.encode('/Users/me/My Docs/报告.txt'),
        '/Users/me/My%20Docs/%E6%8A%A5%E5%91%8A.txt',
      );
      expect(RelayPathCodec.encode('/C/Program Files/app'), '/C/Program%20Files/app');
    });

    test('encodes % ? # so the relay query/header parsers cannot misread them', () {
      expect(RelayPathCodec.encode('/tmp/a%b?c#d'), '/tmp/a%25b%3Fc%23d');
    });

    test('never normalises .. or . segments', () {
      expect(RelayPathCodec.encode('/a/../b/./c'), '/a/../b/./c');
    });

    test('validate rejects empty paths and control characters', () {
      expect(RelayPathCodec.validate(''), 'empty');
      expect(RelayPathCodec.validate('   '), 'empty');
      expect(RelayPathCodec.validate('/a\nb'), 'control_char');
      expect(RelayPathCodec.validate('/a\x7fb'), 'control_char');
      expect(RelayPathCodec.validate('/a b/c'), isNull);
    });

    test('listPath appends the list flags without re-encoding them', () {
      expect(
        RelayPathCodec.listPath('/Users/me/My Docs'),
        '/Users/me/My%20Docs?__tb_list=1',
      );
      expect(
        RelayPathCodec.listPath('/Users/me', includeHidden: true),
        '/Users/me?__tb_list=1&__tb_hidden=1',
      );
    });
  });

  group('RemoteDirListing.parse', () {
    test('preserves server order and maps dir/file entries', () {
      final body = jsonEncode(<String, Object?>{
        'path': '/Users/me',
        'truncated': true,
        'entries': <Object?>[
          <String, Object?>{
            'name': 'sub',
            'type': 'dir',
            'size': 0,
            'mtime': 1700000000,
          },
          <String, Object?>{
            'name': 'a.txt',
            'type': 'file',
            'size': 12,
            'mtime': 1700000001,
          },
          <String, Object?>{'name': 'b.bin', 'type': 'file', 'size': 3},
        ],
      });

      final listing = RemoteDirListing.parse(body, requestedPath: '/');

      expect(listing.path, '/Users/me');
      expect(listing.truncated, isTrue);
      expect(
        listing.entries.map((entry) => entry.name).toList(),
        <String>['sub', 'a.txt', 'b.bin'],
      );
      expect(listing.entries[0].isDir, isTrue);
      expect(listing.entries[0].size, 0);
      // mtime is epoch seconds -> local DateTime.
      expect(
        listing.entries[0].modifiedAt,
        DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true)
            .toLocal(),
      );
      expect(listing.entries[1].isDir, isFalse);
      expect(listing.entries[1].size, 12);
      expect(listing.entries[2].modifiedAt, isNull);
      expect(listing.entries[2].size, 3);
    });

    test('drops malformed entries and falls back to the requested path', () {
      final body = jsonEncode(<String, Object?>{
        'entries': <Object?>[
          <String, Object?>{'name': '', 'type': 'file'},
          <String, Object?>{'name': 'link', 'type': 'symlink'},
          <String, Object?>{'type': 'file'},
          'not-a-map',
          <String, Object?>{'name': 'ok.txt', 'type': 'file', 'size': 1},
        ],
      });

      final listing = RemoteDirListing.parse(body, requestedPath: '/req');

      expect(listing.path, '/req');
      expect(listing.truncated, isFalse);
      expect(listing.entries.map((entry) => entry.name).toList(), <String>[
        'ok.txt',
      ]);
    });

    test('non-JSON and non-object bodies fail as malformed', () {
      expect(
        () => RemoteDirListing.parse('not json', requestedPath: '/'),
        throwsA(
          isA<RemoteFileTunnelException>().having(
            (error) => error.kind,
            'kind',
            RemoteFileTunnelFailure.malformed,
          ),
        ),
      );
      expect(
        () => RemoteDirListing.parse('[]', requestedPath: '/'),
        throwsA(
          isA<RemoteFileTunnelException>().having(
            (error) => error.kind,
            'kind',
            RemoteFileTunnelFailure.malformed,
          ),
        ),
      );
    });
  });

  group('RemoteFileTunnelException.retryable', () {
    test('only busy/desktopTimeout/network are retryable', () {
      const retryable = <RemoteFileTunnelFailure>[
        RemoteFileTunnelFailure.busy,
        RemoteFileTunnelFailure.desktopTimeout,
        RemoteFileTunnelFailure.network,
      ];
      for (final kind in RemoteFileTunnelFailure.values) {
        final error = RemoteFileTunnelException(kind: kind);
        expect(
          error.retryable,
          retryable.contains(kind),
          reason: 'kind=${kind.name}',
        );
      }
    });
  });

  test('relayDirContentType is the desktop listing media type', () {
    expect(relayDirContentType, 'application/vnd.thinkbuddy.dir+json');
  });
}
