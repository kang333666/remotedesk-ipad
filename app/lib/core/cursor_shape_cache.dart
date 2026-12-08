import 'dart:collection';
import 'dart:ui';

class CachedCursorEntry<T> {
  final String id;
  final T image;
  final Offset hotspot;

  const CachedCursorEntry({
    required this.id,
    required this.image,
    required this.hotspot,
  });
}

/// LRU cache for remote cursor shapes keyed by RustDesk cursor shape ID.
/// RustDesk sends full RGBA cursor pixels (`RdEventCursor`) once per unique shape,
/// then sends lightweight `{"name": "cursor_id", "id": "..."}` events whenever
/// Windows switches between arrow, I-beam, hand, resize, wait, etc.
class CursorShapeCache<T> {
  final int maxEntries;
  final void Function(T image)? onDispose;
  final LinkedHashMap<String, CachedCursorEntry<T>> _entries =
      LinkedHashMap<String, CachedCursorEntry<T>>();
  String _activeId = '';

  CursorShapeCache({
    this.maxEntries = 64,
    this.onDispose,
  }) : assert(maxEntries >= 2);

  String get activeId => _activeId;
  int get length => _entries.length;
  CachedCursorEntry<T>? get activeEntry =>
      _activeId.isEmpty ? null : _entries[_activeId];

  bool contains(String id) => _entries.containsKey(id);

  CachedCursorEntry<T> put({
    required String id,
    required T image,
    required Offset hotspot,
    bool makeActive = true,
  }) {
    final prev = _entries.remove(id);
    final next = CachedCursorEntry<T>(id: id, image: image, hotspot: hotspot);
    _entries[id] = next;
    if (makeActive) {
      _activeId = id;
    }
    if (prev != null && !identical(prev.image, image)) {
      onDispose?.call(prev.image);
    }
    _evictIfNeeded();
    return next;
  }

  /// Switches the active cursor to [id] if cached, bumping it to MRU position.
  /// Returns the cached entry on hit, or `null` if the core must be queried.
  CachedCursorEntry<T>? activate(String id) {
    _activeId = id;
    final existing = _entries.remove(id);
    if (existing == null) {
      return null;
    }
    _entries[id] = existing;
    return existing;
  }

  void _evictIfNeeded() {
    while (_entries.length > maxEntries) {
      String? victimKey;
      for (final k in _entries.keys) {
        if (k != _activeId) {
          victimKey = k;
          break;
        }
      }
      if (victimKey == null) break;
      final removed = _entries.remove(victimKey);
      if (removed != null) {
        onDispose?.call(removed.image);
      }
    }
  }

  void clear() {
    final values = _entries.values.toList();
    _entries.clear();
    _activeId = '';
    for (final v in values) {
      onDispose?.call(v.image);
    }
  }
}
