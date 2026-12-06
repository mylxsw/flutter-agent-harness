/// Interface language. Chinese is chosen by `ui.language`, `HARNESS_LANG`,
/// or a `zh` locale; everything else uses English.
class Lang {
  final bool zh;
  const Lang(this.zh);
  static const en = Lang(false), chinese = Lang(true);

  /// Picks the string for the active language.
  String call(String english, String chinese) => zh ? chinese : english;

  static Lang detect(Map<String, String> env, Object? configured) {
    final explicit = env['HARNESS_LANG'] ?? configured;
    if (explicit is String && explicit != 'auto') {
      return explicit.toLowerCase().startsWith('zh') ? chinese : en;
    }
    for (final key in ['LC_ALL', 'LC_MESSAGES', 'LANG', 'LANGUAGE']) {
      final value = env[key];
      if (value == null || value.isEmpty) continue;
      return value.toLowerCase().startsWith('zh') ? chinese : en;
    }
    return en;
  }
}
