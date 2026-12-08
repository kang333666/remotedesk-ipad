/// Serializes calls into the native bridge, whose worker pool can otherwise
/// complete key-down, text, mouse and key-up calls in a different order.
class RemoteInputQueue {
  Future<void> _tail = Future<void>.value();

  Future<void> get idle => _tail;

  Future<void> enqueue(Future<void> Function() action) {
    final result = _tail.then((_) => action());
    // A failed call must not prevent subsequent button/key releases.
    _tail = result.catchError((Object _) {});
    return result;
  }
}
