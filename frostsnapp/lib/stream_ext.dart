import 'dart:async';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:rxdart/rxdart.dart';

/// A stream of a Rust `Broadcast` that holds a Rust sink exactly while it has a listener.
///
/// `attach` registers the sink and returns its registration id; `detach` unregisters it. Backs the
/// `watch()` that `broadcast_handle!` generates.
Stream<T> rustBroadcastStream<T>({
  required Object Function(RustStreamSink<T> sink) attach,
  required void Function(Object id) detach,
}) {
  late final StreamController<T> controller;
  StreamSubscription<T>? upstream;
  Object? id;

  void detachOnce() {
    final attached = id;
    id = null;
    if (attached != null) detach(attached);
  }

  controller = StreamController<T>(
    onListen: () {
      final sink = RustStreamSink<T>();
      // `sink.stream` throws until attach has serialized the sink, so attach comes first.
      // Whatever Rust adds during attach (a BehaviorBroadcast's current value) is buffered by
      // frb and delivered once we listen.
      try {
        id = attach(sink);
      } catch (e, st) {
        controller.addError(e, st);
        controller.close();
        return;
      }
      upstream = sink.stream.listen(
        controller.add,
        onError: controller.addError,
        onDone: () {
          try {
            detachOnce();
          } finally {
            controller.close();
          }
        },
      );
    },
    onCancel: () {
      // frb's stream finishes cancelling only once Rust drops the sink, which is what detach does.
      try {
        detachOnce();
      } catch (_) {
        upstream?.cancel();
        rethrow;
      }
      return upstream?.cancel();
    },
  );
  return controller.stream;
}

/// Shares one upstream subscription among active listeners and replays the
/// latest event to listeners that join while active. When the last listener
/// cancels, the upstream subscription cancels, the cached event clears, and
/// [onIdle] runs to release underlying resources.
class SharedLatestStream<T> extends Stream<T> {
  final Stream<T> Function() _open;
  final FutureOr<void> Function()? _onIdle;

  final _listeners = <StreamController<T>>[];
  StreamSubscription<T>? _upstream;
  Future<void>? _closing;
  bool _seenFirstEvent = false;
  bool _pendingStop = false;
  bool _hasValue = false;
  late T _latest;
  bool _disposed = false;

  SharedLatestStream(this._open, {FutureOr<void> Function()? onIdle})
    : _onIdle = onIdle;

  @override
  bool get isBroadcast => true;

  @override
  StreamSubscription<T> listen(
    void Function(T event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    late final StreamController<T> controller;
    controller = StreamController<T>(
      onCancel: () {
        _listeners.remove(controller);
        if (_listeners.isEmpty) {
          return _requestStop();
        }
        return null;
      },
    );
    if (_hasValue) {
      controller.add(_latest);
    }
    _listeners.add(controller);
    final sub = controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    if (_disposed) {
      unawaited(controller.close());
      return sub;
    }
    _pendingStop = false;
    if (_upstream == null) {
      _ensureStarted();
    }
    return sub;
  }

  void _ensureStarted() {
    final closing = _closing;
    if (closing != null) {
      unawaited(
        closing.whenComplete(() {
          if (_listeners.isNotEmpty && _upstream == null && !_disposed) {
            _startNow();
          }
        }),
      );
      return;
    }
    _startNow();
  }

  void _startNow() {
    _seenFirstEvent = false;
    _pendingStop = false;
    _hasValue = false;
    StreamSubscription<T>? sub;
    sub = _open().listen(
      (data) {
        if (!identical(_upstream, sub)) return;
        _seenFirstEvent = true;
        if (_pendingStop || _listeners.isEmpty || _disposed) {
          unawaited(_finishStop());
          return;
        }
        _latest = data;
        _hasValue = true;
        for (final listener in List.of(_listeners)) {
          if (!listener.isClosed) listener.add(data);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!identical(_upstream, sub)) return;
        _seenFirstEvent = true;
        if (_pendingStop || _listeners.isEmpty || _disposed) {
          unawaited(_finishStop());
          return;
        }
        for (final listener in List.of(_listeners)) {
          if (!listener.isClosed) listener.addError(error, stackTrace);
        }
      },
      onDone: () {
        if (!identical(_upstream, sub)) return;
        _upstream = null;
        _seenFirstEvent = false;
        _pendingStop = false;
        _hasValue = false;
      },
    );
    _upstream = sub;
  }

  Future<void>? _requestStop() {
    if (_upstream == null) return null;
    if (!_seenFirstEvent) {
      // Wait for the initial event before detaching so an in-flight worker-side
      // subscribe finishes before [onIdle] tears the stream down.
      _pendingStop = true;
      return null;
    }
    return _finishStop();
  }

  Future<void> _finishStop() {
    final sub = _upstream;
    _upstream = null;
    _seenFirstEvent = false;
    _pendingStop = false;
    _hasValue = false;
    final future = () async {
      // Drop the Rust sink first so FRB's stream cancel completes promptly,
      // and finish [onIdle] before any new listener re-subscribes.
      await _onIdle?.call();
      if (sub != null) unawaited(sub.cancel());
    }();
    _closing = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_closing, future)) _closing = null;
      }),
    );
    return future;
  }

  /// Tears down any active subscription and closes every listener, used when
  /// the underlying wallet disappears.
  Future<void> close() async {
    _disposed = true;
    for (final listener in List.of(_listeners)) {
      if (!listener.isClosed) unawaited(listener.close());
    }
    _listeners.clear();
    if (_upstream != null) {
      await _finishStop();
    } else {
      await _onIdle?.call();
    }
  }
}

extension StreamToBehaviorSubjectExtension<T> on Stream<T> {
  /// Converts the current [Stream<T>] into a [BehaviorSubject<T>].
  ///
  /// [seedValue] is an optional initial value that the BehaviorSubject holds.
  BehaviorSubject<T> toBehaviorSubject({T? seedValue}) {
    // Initialize the BehaviorSubject with a seed value if provided
    final BehaviorSubject<T> subject = seedValue != null
        ? BehaviorSubject.seeded(seedValue)
        : BehaviorSubject<T>();

    // Listen to the original stream and forward events to the BehaviorSubject
    listen(
      (data) => subject.add(data),
      onError: (error) => subject.addError(error),
      onDone: () {
        subject.close();
      },
    );

    return subject;
  }

  /// Converts the current [Stream<T>] into a [ReplaySubject<T>].
  ///
  /// [bufferSize] determines how many past events to replay to new subscribers.
  /// If [bufferSize] is not provided, the ReplaySubject will buffer all events.
  ReplaySubject<T> toReplaySubject({int? bufferSize}) {
    // Initialize the ReplaySubject with an optional buffer size
    final ReplaySubject<T> subject = bufferSize != null
        ? ReplaySubject<T>(maxSize: bufferSize)
        : ReplaySubject<T>();

    // Listen to the original stream and forward events to the ReplaySubject
    listen(
      (data) => subject.add(data),
      onError: (error) => subject.addError(error),
      onDone: () {
        subject.close();
      },
    );

    return subject;
  }
}

extension StreamCompletionFuture<T> on Stream<T> {
  Future<void> get completionFuture {
    final Completer<void> completer = Completer<void>();

    listen(
      (event) {
        // Do nothing with the events
      },
      onDone: () {
        completer.complete();
      },
      onError: (error) {
        completer.completeError(error);
      },
      cancelOnError: true,
    );

    return completer.future;
  }
}

Future<T> select<T>(Iterable<Future<T>> futures, {Function? catchError}) async {
  var res = Stream<T>.fromFutures(futures).first;
  return await (catchError == null ? res : res.catchError(catchError));
}
