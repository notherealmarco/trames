/// A diagnostic log of on-board detection, for test rides: only in builds
/// made with `--dart-define=BOARD_LOG=true`, as JSON lines in the app's
/// external files folder (`Android/data/<app id>/files/board_log.jsonl`).
library;

export 'board_log_stub.dart' if (dart.library.io) 'board_log_io.dart';
