import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';

/// What the app says about database types. Every fact comes from the engine's
/// registry ([DriverInfoDto]); there is no list of databases here.

/// The settings that have a place of their own in [ConnectionSettingsDto].
/// Every other field key is one of its options.
abstract final class SettingKeys {
  static const String host = 'host';
  static const String port = 'port';
  static const String database = 'database';
  static const String username = 'username';
  static const String filePath = 'file_path';
  static const Set<String> reserved = <String>{host, port, database, username, filePath};
}

/// What [s] holds for the field [f]; an option that is not set has the
/// field's default.
String settingValue(ConnectionSettingsDto s, DriverFieldDto f) => switch (f.key) {
  SettingKeys.host => s.host,
  SettingKeys.port => s.port == 0 ? '' : '${s.port}',
  SettingKeys.database => s.database,
  SettingKeys.username => s.username,
  SettingKeys.filePath => s.filePath,
  _ => s.options.where((OptionDto o) => o.key == f.key).firstOrNull?.value ?? f.defaultValue,
};

/// Where settings point, for lists: the file, host:port/database, or for a
/// type without a host the first field that says where the server is.
String settingsTarget(ConnectionSettingsDto s, DriverInfoDto? d) {
  if (s.filePath.isNotEmpty && (d?.fileBased ?? true)) {
    return s.filePath;
  }
  final server = s.host.isNotEmpty
      ? (s.port == 0 ? s.host : '${s.host}:${s.port}')
      : d?.fields
                .where((DriverFieldDto f) => f.endpoint)
                .map((DriverFieldDto f) => settingValue(s, f))
                .where((String v) => v.isNotEmpty)
                .firstOrNull ??
            '';
  return <String>[server, s.database].where((String v) => v.isNotEmpty).join('/');
}

/// Heading of a group of database types.
String categoryLabel(DriverCategoryDto c) => switch (c) {
  DriverCategoryDto.localFile => 'Files on this computer',
  DriverCategoryDto.relational => 'Relational servers',
  DriverCategoryDto.analytical => 'Analytical servers',
  DriverCategoryDto.cloudWarehouse => 'Cloud warehouses',
  DriverCategoryDto.other => 'Other',
};

/// The same, short enough for a list of filters.
String categoryFilterLabel(DriverCategoryDto c) => switch (c) {
  DriverCategoryDto.localFile => 'Files',
  DriverCategoryDto.relational => 'Relational',
  DriverCategoryDto.analytical => 'Analytical',
  DriverCategoryDto.cloudWarehouse => 'Cloud warehouses',
  DriverCategoryDto.other => 'Other',
};

/// One database type of a category, as a screen reader says it.
String _categoryNoun(DriverCategoryDto c) => switch (c) {
  DriverCategoryDto.localFile => 'file on this computer',
  DriverCategoryDto.relational => 'relational server',
  DriverCategoryDto.analytical => 'analytical server',
  DriverCategoryDto.cloudWarehouse => 'cloud warehouse',
  DriverCategoryDto.other => 'other database',
};

String supportLabel(SupportLevelDto level) => switch (level) {
  SupportLevelDto.tested => 'Tested',
  SupportLevelDto.partlyTested => 'Partly tested',
  SupportLevelDto.untested => 'Untested',
};

HdsTone supportTone(SupportLevelDto level) => switch (level) {
  SupportLevelDto.tested => HdsTone.success,
  SupportLevelDto.partlyTested => HdsTone.info,
  SupportLevelDto.untested => HdsTone.warning,
};

/// What was tested, against which versions, and what is known to be missing.
String supportDetails(DriverInfoDto d) {
  final versions = d.support.versions.map((String v) => '${d.label} $v').join(', ');
  final tested = switch (d.support.level) {
    SupportLevelDto.untested =>
      'Untested. No test has run against a real server of this kind. It may fail or read the structure of tables wrongly.',
    SupportLevelDto.tested => versions.isEmpty ? 'Tested.' : 'Tested with $versions.',
    SupportLevelDto.partlyTested => versions.isEmpty ? 'Partly tested.' : 'Partly tested with $versions.',
  };
  return <String>[tested, ...d.support.limits].join(' ');
}

IconData driverIcon(DriverInfoDto? d) => switch (d?.category) {
  DriverCategoryDto.localFile => Icons.insert_drive_file_outlined,
  DriverCategoryDto.analytical => Icons.analytics_outlined,
  DriverCategoryDto.cloudWarehouse => Icons.cloud_outlined,
  _ => Icons.dns_outlined,
};

/// "PostgreSQL, relational server, tested"
String driverSemantics(DriverInfoDto d) => '${d.label}, ${_categoryNoun(d.category)}, ${supportLabel(d.support.level).toLowerCase()}';

/// The TLS modes in the words of the form.
String tlsModeLabel(TlsModeDto m) => switch (m) {
  TlsModeDto.disable => 'Disable',
  TlsModeDto.prefer => 'Prefer (use when offered)',
  TlsModeDto.require => 'Require (encrypt, no verification)',
  TlsModeDto.verifyFull => 'Verify full (certificate and host name)',
};

/// What keeps a read-only connection from changing data.
String readOnlyDetails(ReadOnlyLevelDto level) => switch (level) {
  ReadOnlyLevelDto.serverEnforced => 'Only statements that read data are allowed. The database refuses changes too.',
  ReadOnlyLevelDto.serverChecked =>
    'Only statements that read data are allowed. The app asks the server what each statement does before it runs.',
  ReadOnlyLevelDto.clientOnly => 'Only statements that read data are allowed. Only the app checks this; the server does not.',
};

/// The database types by category, in the order of [DriverCategoryDto];
/// inside a category in the engine's order. Empty categories are left out.
List<(DriverCategoryDto, List<DriverInfoDto>)> groupDrivers(List<DriverInfoDto> drivers) => <(DriverCategoryDto, List<DriverInfoDto>)>[
  for (final c in DriverCategoryDto.values)
    if (drivers.any((DriverInfoDto d) => d.category == c)) (c, drivers.where((DriverInfoDto d) => d.category == c).toList()),
];

/// The database types that match every word of [query], best match first:
/// names that begin with it, then names, other names, and categories that
/// contain it. Case and accents do not matter. An empty query matches all.
List<DriverInfoDto> searchDrivers(List<DriverInfoDto> drivers, String query) {
  final words = foldText(query).split(RegExp(r'\s+')).where((String w) => w.isNotEmpty).toList();
  if (words.isEmpty) {
    return List<DriverInfoDto>.of(drivers);
  }
  final phrase = words.join(' ');
  int? rank(DriverInfoDto d) {
    final label = foldText(d.label);
    final names = <String>[label, d.token, for (final a in d.aliases) foldText(a)].join(' ');
    final all = '$names ${foldText(categoryLabel(d.category))} ${foldText(categoryFilterLabel(d.category))}';
    if (label.startsWith(phrase)) {
      return 0;
    }
    if (words.every(label.contains)) {
      return 1;
    }
    if (words.every(names.contains)) {
      return 2;
    }
    return words.every(all.contains) ? 3 : null;
  }

  final ranked = <List<DriverInfoDto>>[<DriverInfoDto>[], <DriverInfoDto>[], <DriverInfoDto>[], <DriverInfoDto>[]];
  for (final d in drivers) {
    final r = rank(d);
    if (r != null) {
      ranked[r].add(d);
    }
  }
  return <DriverInfoDto>[for (final r in ranked) ...r];
}

/// Lower case without the accents of Latin letters, for searching.
String foldText(String text) {
  final out = StringBuffer();
  for (final char in text.toLowerCase().split('')) {
    // An accent written as a character of its own.
    final code = char.codeUnitAt(0);
    if (code >= 0x300 && code <= 0x36f) {
      continue;
    }
    out.write(_accents[char] ?? char);
  }
  return out.toString();
}

final Map<String, String> _accents = <String, String>{
  for (final (String plain, String accented) in const <(String, String)>[
    ('a', 'àáâãäåāăą'),
    ('c', 'çćĉċč'),
    ('d', 'ďđ'),
    ('e', 'èéêëēĕėęě'),
    ('g', 'ĝğġģ'),
    ('h', 'ĥħ'),
    ('i', 'ìíîïĩīĭįı'),
    ('j', 'ĵ'),
    ('k', 'ķ'),
    ('l', 'ĺļľŀł'),
    ('n', 'ñńņň'),
    ('o', 'òóôõöøōŏő'),
    ('r', 'ŕŗř'),
    ('s', 'śŝşšș'),
    ('t', 'ţťŧț'),
    ('u', 'ùúûüũūŭůűų'),
    ('w', 'ŵ'),
    ('y', 'ýÿŷ'),
    ('z', 'źżž'),
  ])
    for (final char in accented.split('')) char: plain,
};
