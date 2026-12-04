import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/branding/app_brand.dart';

void main() {
  test('identity copy names the product and never the upstream client', () {
    for (final locale in ['en', 'zh', 'zh_Hans', 'zh_Hant', 'ko', 'ru', 'tr']) {
      final prompt = AppBrand.defaultIdentityPrompt(locale);
      expect(prompt, contains(AppBrand.appName));
      expect(prompt, isNot(contains('Kelivo')));
      expect(prompt.trim(), isNotEmpty);
    }
  });

  test('Chinese locales get Chinese copy, everything else English', () {
    expect(AppBrand.defaultIdentityPrompt('zh'), contains('你是 ThinkBuddy'));
    expect(
      AppBrand.defaultIdentityPrompt('zh_Hans'),
      contains('你是 ThinkBuddy'),
    );
    expect(
      AppBrand.defaultIdentityPrompt('zh-Hant'),
      contains('你是 ThinkBuddy'),
    );
    expect(AppBrand.defaultIdentityPrompt('zh_TW'), contains('你是 ThinkBuddy'));
    expect(
      AppBrand.defaultIdentityPrompt('en'),
      contains('You are ThinkBuddy'),
    );
    expect(
      AppBrand.defaultIdentityPrompt('ko'),
      contains('You are ThinkBuddy'),
    );
  });

  test('traditional Chinese copy is not simplified copy', () {
    final traditional = AppBrand.defaultIdentityPrompt('zh_Hant');
    expect(traditional, contains('學習'));
    expect(traditional, isNot(contains('学习')));
  });
}
