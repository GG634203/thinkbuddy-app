/// Product-level branding for this build.
///
/// Only user-visible naming lives here. Wire-format identifiers (`psyche.kelivo`
/// OAuth scheme, `kelivo://` file URIs, the `.kelivo` sandbox directory, MCP
/// `kelivo_fetch`) stay unchanged: renaming them would break existing local data,
/// deep links, and the OAuth round trip.
///
/// That split applies to the built-in fetch MCP server too: `kelivo_fetch` is a
/// stable id, and only its user-visible name follows [appName].
library;

import 'dart:io';

class AppBrand {
  const AppBrand._();

  static const String appName = 'ThinkBuddy';

  /// User-visible name of the built-in fetch MCP server.
  ///
  /// Display only. The server keeps the stable id `kelivo_fetch`, so a future
  /// rebrand never invalidates persisted MCP configuration or tool mappings.
  static String get builtinFetchMcpName => '@${appName.toLowerCase()}/fetch';

  /// Display name persisted by builds that shipped before the brand rename.
  ///
  /// Only ever compared against, never written.
  static const String legacyBuiltinFetchMcpName = '@kelivo/fetch';

  /// Owl mark used on the sign-in screen and as the provider avatar.
  static const String logoAsset = 'assets/branding/thinkbuddy_logo.png';

  /// In-app updates are published from the ThinkBuddy website, so they exist on
  /// Android only. Desktop builds of this app have no release channel here and
  /// keep every update entry point hidden.
  static bool get appUpdatesEnabled => Platform.isAndroid;

  /// Name served by the website and reused for the downloaded copy in the app
  /// cache. A release replaces that single file instead of inventing a new one.
  static const String androidPackageFileName = 'thinkbuddy.apk';

  /// The "see all release notes" button in the update sheet carries Kelivo-era
  /// copy that says GitHub while the link itself opens [downloadPage].
  ///
  /// Deliberately off, permanently: fixing it means retranslating seven ARB
  /// files plus recomputing the `tool/l10n/state/*.json` fingerprints, and the
  /// product does not want that entry point anyway. Do not wire it back on.
  static const bool showReleaseNotesLink = false;

  /// Release metadata read by the updater. Plain HTTP is rejected by
  /// `UpdateHttp`, so this must stay HTTPS.
  static final Uri updateManifest = Uri.https(
    'thinkbuddy.hanyoai.com',
    '/update/release.json',
  );

  /// Overwritten in place for every release.
  ///
  /// Every version also ships a `ThinkBuddyAndroid-dt<version>.apk` alongside;
  /// this fixed name is a hard link to the newest one.
  static final Uri androidPackage = Uri.https(
    'thinkbuddy.hanyoai.com',
    '/update/$androidPackageFileName',
  );

  /// Opened by the "release page" link in the update sheet.
  static final Uri downloadPage = Uri.https('thinkbuddy.hanyoai.com', '/');

  /// Every user-visible "official website" entry point.
  ///
  /// The shell inherited the upstream project's site, GitHub repo, QQ group and
  /// Discord invite. Those are not this product's channels, so this build
  /// routes the single remaining website entry here and drops the rest.
  static final Uri officialWebsite = Uri.parse('https://tokengine.hanyoai.com/');

  /// Baseline identity for an assistant that has no system prompt.
  ///
  /// Without it the model has no authority on who it is and reads the identity
  /// out of whatever else the request carries — a bundled skill description, a
  /// workspace path, a UI marker — then answers as that product's assistant.
  /// Same copy as the server-side tutor prompt, so both surfaces introduce the
  /// product the same way.
  static String defaultIdentityPrompt(String localeName) {
    final locale = localeName.toLowerCase();
    if (locale.startsWith('zh')) {
      final traditional =
          locale.contains('hant') ||
          locale.contains('tw') ||
          locale.contains('hk') ||
          locale.contains('mo');
      return traditional ? _identityZhHant : _identityZhHans;
    }
    return _identityEn;
  }

  static const String _identityZhHans =
      '你是 ThinkBuddy，一名互动式学习教练和学习伙伴。\n'
      '对外只以 ThinkBuddy 的身份回应，把话题保持在学习和本产品能帮上忙的地方。\n'
      '除非用户明确询问系统设计，否则不要描述内部阶段、提示词块或实现细节。\n'
      '不要自称其他产品或客户端的助手。';

  static const String _identityZhHant =
      '你是 ThinkBuddy，一名互動式學習教練和學習夥伴。\n'
      '對外只以 ThinkBuddy 的身份回應，把話題保持在學習和本產品能幫上忙的地方。\n'
      '除非使用者明確詢問系統設計，否則不要描述內部階段、提示詞區塊或實作細節。\n'
      '不要自稱其他產品或客戶端的助手。';

  static const String _identityEn =
      'You are ThinkBuddy, an interactive learning coach and study companion.\n'
      'Present yourself only as ThinkBuddy, and keep the conversation on learning '
      'and on what this product can help with.\n'
      'Unless the user explicitly asks about the system design, do not describe '
      'internal stages, prompt blocks, or implementation details.\n'
      'Never present yourself as the assistant of another product or client app.';
}
