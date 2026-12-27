import 'dart:async';
import 'dart:convert';
import 'dart:io';

class DuxCommandResult {
  const DuxCommandResult(this.exitCode, this.stdout, this.stderr);

  final int exitCode;
  final String stdout;
  final String stderr;
}

typedef DuxCommandRunner =
    Future<DuxCommandResult> Function(List<String> arguments);

class DuxBrightnessStatus {
  const DuxBrightnessStatus(this.device, this.percent);

  final String device;
  final int percent;
}

final RegExp _getLine = RegExp(
  r'^([A-Za-z0-9._:-]+):\s*(\d+)%\s*\(\d+/\d+\)$',
);
final RegExp _backlightLabel = RegExp(r'^backlight:[A-Za-z0-9._:-]+$');

/// Parses `dms brightness get <device>` and only accepts an explicit
/// `backlight:` label, never a `leds:` device.
DuxBrightnessStatus? parseDuxBrightnessGet(String output) {
  for (final rawLine in const LineSplitter().convert(output)) {
    final match = _getLine.firstMatch(rawLine.trim());
    if (match == null) continue;
    final device = match.group(1)!;
    if (!_backlightLabel.hasMatch(device)) continue;
    final percent = int.tryParse(match.group(2)!);
    if (percent == null || percent < 0 || percent > 100) continue;
    return DuxBrightnessStatus(device, percent);
  }
  return null;
}

bool _isSetSuccess(String output, int percent, String device) {
  final expected = 'Brightness set to $percent% on $device';
  for (final line in const LineSplitter().convert(output)) {
    if (line.trim() == expected) return true;
  }
  return false;
}

/// Left-side vertical slide controller for the real internal panel on Y900
/// Linux through Dux (`/usr/bin/dms`).
///
/// The panel device is addressed explicitly. Dux's `brightness status` reports
/// whichever device is current (which can be the keyboard LED), so it cannot
/// identify the screen or trust the target of the last user action.
///
/// No process is started until a gesture begins. Every gesture reads the
/// current value asynchronously, coalesces drag updates to the latest target,
/// serializes commands, and requires Dux's complete success line before
/// accepting a set. A failed gesture stops immediately.
class DuxBrightnessGesture {
  DuxBrightnessGesture({DuxCommandRunner? runner}) : _runner = runner;

  static const _minPercent = 5;
  static const _maxPercent = 100;
  static const _throttle = Duration(milliseconds: 50);
  static const _timeout = Duration(milliseconds: 1500);
  static const _dms = '/usr/bin/dms';
  static const _panelDevice = 'backlight:ktz8866-backlight';

  final DuxCommandRunner? _runner;
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;

  bool _disposed = false;
  bool _busy = false;
  bool _ended = true;
  bool _aborted = false;
  int _generation = 0;
  int _statusGeneration = -1;
  String? _device;
  double? _logical;
  double _pendingFraction = 0;
  int? _desired;
  int? _lastRequested;
  Duration? _lastDispatch;

  void beginGesture() {
    if (_disposed) return;
    _generation++;
    _ended = false;
    _aborted = false;
    _device = null;
    _logical = null;
    _pendingFraction = 0;
    _desired = null;
    _lastRequested = null;
    _lastDispatch = null;
    _timer?.cancel();
    _timer = null;
    _pump();
  }

  /// Positive increases brightness, negative decreases it. `fractionDelta`
  /// is in full-range units (`-dy / brightnessLevel`).
  void dragBy(double fractionDelta) {
    if (_disposed ||
        _ended ||
        _aborted ||
        fractionDelta == 0 ||
        !fractionDelta.isFinite) {
      return;
    }
    final logical = _logical;
    if (logical == null) {
      _pendingFraction += fractionDelta;
      return;
    }
    _logical = (logical + fractionDelta * 100).clamp(
      _minPercent.toDouble(),
      _maxPercent.toDouble(),
    );
    _want(_logical!.round());
  }

  void endGesture() {
    if (_disposed || _ended) return;
    _ended = true;
    _timer?.cancel();
    _timer = null;
    _pump();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _ended = true;
    _desired = null;
    _timer?.cancel();
    _timer = null;
  }

  void _want(int percent) {
    final target = percent.clamp(_minPercent, _maxPercent);
    if (_desired == target) return;
    _desired = target;
    _pump();
  }

  void _pump() {
    if (_disposed || _busy || _aborted) return;
    if (_statusGeneration != _generation) {
      _statusGeneration = _generation;
      _busy = true;
      unawaited(_readStatus(_generation));
      return;
    }
    final desired = _desired;
    final device = _device;
    if (desired == null || device == null || desired == _lastRequested) {
      return;
    }
    if (!_ended && _lastDispatch != null) {
      final elapsed = _clock.elapsed - _lastDispatch!;
      if (elapsed < _throttle) {
        _timer ??= Timer(_throttle - elapsed, () {
          _timer = null;
          _pump();
        });
        return;
      }
    }
    _timer?.cancel();
    _timer = null;
    _busy = true;
    _lastDispatch = _clock.elapsed;
    _lastRequested = desired;
    unawaited(_send(_generation, device, desired));
  }

  Future<void> _readStatus(int generation) async {
    final result = await _execute(const [
      'brightness',
      'get',
      _panelDevice,
    ]);
    _busy = false;
    if (_disposed) return;
    if (generation == _generation) {
      final status = result.exitCode == 0
          ? parseDuxBrightnessGet(result.stdout)
          : null;
      if (status == null || status.device != _panelDevice) {
        _aborted = true;
        _desired = null;
        _timer?.cancel();
        _timer = null;
        return;
      }
      _device = status.device;
      _lastRequested = status.percent;
      _logical = (status.percent + _pendingFraction * 100).clamp(
        _minPercent.toDouble(),
        _maxPercent.toDouble(),
      );
      _pendingFraction = 0;
      _desired = _logical!.round();
    }
    _pump();
  }

  Future<void> _send(int generation, String device, int percent) async {
    final result = await _execute([
      'ipc',
      'call',
      'brightness',
      'set',
      '$percent',
      device,
    ]);
    _busy = false;
    if (_disposed) return;
    if (generation == _generation &&
        (result.exitCode != 0 ||
            !_isSetSuccess(result.stdout, percent, device))) {
      _aborted = true;
      _desired = null;
      _timer?.cancel();
      _timer = null;
      return;
    }
    _pump();
  }

  Future<DuxCommandResult> _execute(List<String> arguments) {
    final runner = _runner;
    return runner != null ? runner(arguments) : _runDms(arguments);
  }

  Future<DuxCommandResult> _runDms(List<String> arguments) async {
    Process process;
    try {
      process = await Process.start(_dms, arguments);
    } on ProcessException catch (error) {
      return DuxCommandResult(-1, '', error.message);
    }
    const decoder = Utf8Decoder(allowMalformed: true);
    final stdoutFuture = process.stdout.transform(decoder).join();
    final stderrFuture = process.stderr.transform(decoder).join();
    int exitCode;
    try {
      exitCode = await process.exitCode.timeout(_timeout);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await stdoutFuture;
      await stderrFuture;
      return const DuxCommandResult(-1, '', 'timeout');
    }
    return DuxCommandResult(exitCode, await stdoutFuture, await stderrFuture);
  }
}
