/// A table that data-quality rules are about: its own name, and where it is.
typedef QualityTable = ({String table, String place});

/// One part of a catalog key as it was before the engine escaped it. Only the
/// slash and the percent sign are escaped, so this is not URL decoding, which
/// refuses other letters beside a percent sign.
String decodeKeyPart(String part) => part.replaceAll('%2F', '/').replaceAll('%25', '%');

/// Read a table's catalog key: `warehouse:<warehouse>/<schema>/<table>` or
/// `connection:<connection>/<database>/<schema>/<table>`, where the database
/// and the schema may be empty. In each part `%2F` stands for a slash and
/// `%25` for a percent sign. A key of another form keeps its last part as the
/// name and is itself the place.
QualityTable qualityTable(String key) {
  final colon = key.indexOf(':');
  final scheme = colon < 0 ? '' : key.substring(0, colon);
  final parts = key.substring(colon + 1).split('/').map(decodeKeyPart).toList();
  return switch ((scheme, parts)) {
    ('warehouse', [final String warehouse, final String schema, final String table]) => (
      table: table,
      place: 'warehouse $warehouse, $schema',
    ),
    ('connection', [final String connection, final String database, final String schema, final String table]) => (
      table: table,
      place: <String>[connection, if (database.isNotEmpty) database, if (schema.isNotEmpty) schema].join(', '),
    ),
    _ => (table: parts.last, place: parts.last == key ? '' : key),
  };
}

/// Where an asset is, for a second line: from the key for a table, else
/// [location] as the engine worded it.
String catalogPlace(String key, String location) {
  if (!key.startsWith('warehouse:') && !key.startsWith('connection:')) {
    return location;
  }
  final place = qualityTable(key).place;
  return place == key ? location : place;
}

/// Whether an asset's name or place holds [filter], which is in lower case.
/// The place is matched as it is shown and as the engine worded it.
bool catalogMatches(String filter, {required String key, required String name, required String location}) =>
    filter.isEmpty || <String>[name, location, catalogPlace(key, location)].any((String s) => s.toLowerCase().contains(filter));

/// Both parts on one line, for menus and sentences: `orders (warehouse sales, main)`.
String qualityTableLabel(String key) {
  final t = qualityTable(key);
  return t.place.isEmpty ? t.table : '${t.table} (${t.place})';
}

/// An asset's own name, from its key alone. The key of a file or notebook
/// holds its path as it is, without escapes.
String catalogKeyName(String key) {
  final last = key.substring(key.indexOf(':') + 1).split('/').last;
  return key.startsWith('file:') || key.startsWith('notebook:') ? last : decodeKeyPart(last);
}
