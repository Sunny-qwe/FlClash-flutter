/// YAML profiles may carry .inf/.nan (e.g. from a script); JSON cannot.
/// Clamp non-finite doubles so one such value cannot fail the whole setup
/// with "Converting object to an encodable object failed: Infinity".
Object? jsonSafe(Object? value) => switch (value) {
  double() when value.isNaN => null,
  double() when value.isInfinite => value.isNegative ? -1e308 : 1e308,
  Map() => {for (final e in value.entries) e.key: jsonSafe(e.value)},
  List() => [for (final e in value) jsonSafe(e)],
  _ => value,
};
