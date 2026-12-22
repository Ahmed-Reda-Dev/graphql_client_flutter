/// A decoded JSON object, as produced by `jsonDecode`.
typedef JsonMap = Map<String, dynamic>;

/// Whether [value] is made only of JSON types (null, bool, finite numbers,
/// String, lists and string-keyed maps), so it can be saved and restored as
/// is.
bool isJsonValue(Object? value) => switch (value) {
      null || bool() || String() => true,
      final num number => number.isFinite,
      final List<Object?> list => list.every(isJsonValue),
      final Map<String, Object?> map => map.values.every(isJsonValue),
      _ => false,
    };

/// A copy of [json], a JSON value, that shares no list or map with it.
JsonMap copyJson(JsonMap json) =>
    {for (final entry in json.entries) entry.key: _copyValue(entry.value)};

Object? _copyValue(Object? value) => switch (value) {
      final List<Object?> list => list.map(_copyValue).toList(),
      final Map<String, Object?> map => copyJson(map),
      _ => value,
    };
