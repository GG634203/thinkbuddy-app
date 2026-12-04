import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/services/persona/persona_service.dart';

const _fixture = {
  'version': 1,
  'items': [
    {
      'slug': 'teacher',
      'displayName': '老师',
      'category': 'education',
      'description': 'Patient tutor',
      'body': '# Teacher\nAsk one question.',
    },
    {
      'slug': 'coder',
      'displayName': '程序员',
      'category': 'code',
      'description': 'Pair programmer',
      'body': '# Coder',
    },
    {
      'slug': 'marketer',
      'displayName': '营销专家',
      'category': 'marketing',
      'description': 'Growth marketer',
      'body': '# Marketer',
    },
  ],
};

class _TextBundle extends CachingAssetBundle {
  _TextBundle(this.value);

  final String value;
  int loads = 0;

  @override
  Future<ByteData> load(String key) async {
    if (key != PersonaService.assetPath) {
      throw FlutterError('unexpected asset $key');
    }
    loads++;
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(value)));
  }
}

class _FailingBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    throw FlutterError('missing asset $key');
  }
}

Future<PersonaService> _loadedService() async {
  final service = PersonaService(bundle: _TextBundle(jsonEncode(_fixture)));
  await service.load();
  return service;
}

void main() {
  test('load decodes the catalog once and indexes it by slug', () async {
    final bundle = _TextBundle(jsonEncode(_fixture));
    final service = PersonaService(bundle: bundle);
    expect(service.isLoaded, isFalse);

    await service.load();
    await service.load();

    expect(bundle.loads, 1);
    expect(service.isLoaded, isTrue);
    expect(service.all, hasLength(3));
    expect(service.bySlug('teacher')?.displayName, '老师');
    expect(service.bySlug(null), isNull);
    expect(service.bySlug('missing'), isNull);
  });

  test(
    'search matches display name, description, and slug case-insensitively',
    () async {
      final service = await _loadedService();

      expect(service.search(''), hasLength(3));
      expect(service.search('老师').single.slug, 'teacher');
      expect(service.search('PATIENT').single.slug, 'teacher');
      expect(service.search('CODER').single.slug, 'coder');
      expect(service.search('growth').single.slug, 'marketer');
      expect(service.search('   '), hasLength(3));
      expect(service.search('nobody'), isEmpty);
    },
  );

  test('search filters by category and treats all as unfiltered', () async {
    final service = await _loadedService();

    expect(service.search('', category: 'education').single.slug, 'teacher');
    expect(service.search('', category: 'all'), hasLength(3));
    expect(service.search('', category: null), hasLength(3));
    expect(service.search('老师', category: 'marketing'), isEmpty);
    expect(service.search('', category: 'unknown'), isEmpty);
  });

  test(
    'categories keep the canonical order and append unknown ones sorted',
    () async {
      final service = await _loadedService();
      expect(service.categories, ['education', 'marketing', 'code']);
    },
  );

  test('a failed load degrades to an empty catalog without throwing', () async {
    final service = PersonaService(bundle: _FailingBundle());
    await service.load();
    expect(service.isLoaded, isTrue);
    expect(service.all, isEmpty);
    expect(service.bySlug('teacher'), isNull);
    expect(service.search('anything'), isEmpty);
  });
}
