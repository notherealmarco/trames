/// No log where there is no file system (web).
class BoardLog {
  static const enabled = false;
  static Future<void> open() async {}
  static void write(String event, Map<String, Object?> data) {}
}
