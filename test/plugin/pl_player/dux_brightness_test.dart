import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/plugin/pl_player/utils/dux_brightness.dart';

int _failures = 0;

void check(bool ok, String name) {
  if (ok) {
    stdout.writeln('PASS $name');
  } else {
    _failures++;
    stderr.writeln('FAIL $name');
  }
}

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

DuxCommandResult okStatus(int percent, [String device = 'backlight:ktz8866-backlight']) =>
    DuxCommandResult(0, '$device: $percent% (614/4095)\n', '');

DuxCommandResult okSet(int percent, String device) =>
    DuxCommandResult(0, 'Brightness set to $percent% on $device\n', '');

bool isStatus(List<String> args) =>
    args.length == 3 && args[0] == 'brightness' && args[1] == 'get';

class FakeDms {
  FakeDms(this.handler);

  final Future<DuxCommandResult> Function(List<String> args) handler;
  final List<List<String>> commands = [];
  int active = 0;
  int maxActive = 0;

  Future<DuxCommandResult> call(List<String> args) async {
    commands.add(List.of(args));
    active++;
    if (active > maxActive) maxActive = active;
    try {
      return await handler(args);
    } finally {
      active--;
    }
  }

  List<List<String>> get sets => commands
      .where((c) => c.length >= 6 && c[2] == 'brightness' && c[3] == 'set')
      .toList();
  List<int> get setPercents => sets.map((c) => int.parse(c[4])).toList();
  int get statuses => commands.where(isStatus).length;
}

Future<void> main() async {
  // Parsing only accepts an explicit backlight device.
  final parsed = parseDuxBrightnessGet(
      'backlight:ktz8866-backlight: 15% (614/4095)\n');
  check(parsed != null &&
      parsed.device == 'backlight:ktz8866-backlight' &&
      parsed.percent == 15, 'get parser accepts backlight');
  check(parseDuxBrightnessGet(
      'leds:lenovo:white:kbd_backlight: 42% (1/1)\n') == null,
      'get parser rejects leds');
  check(parseDuxBrightnessGet('backlight:ktz8866-backlight: 101% (4096/4095)\n') == null,
      'get parser rejects out of range');
  check(parseDuxBrightnessGet('error: bad usage\n') == null,
      'get parser rejects error text');

  // No process before gesture; status read at start; throttle coalesces; final flush.
  {
    var current = 15;
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) {
        await wait(3);
        return okStatus(current);
      }
      await wait(8);
      current = int.parse(args[4]);
      return okSet(current, args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    await wait(30);
    check(fake.commands.isEmpty, 'no process without gesture');
    c.beginGesture();
    await wait(20);
    check(fake.statuses == 1, 'one status read at gesture start');
    for (var i = 0; i < 20; i++) {
      c.dragBy(0.005); // 15 -> 25
      await wait(3);
    }
    c.endGesture();
    await wait(200);
    final sets = fake.setPercents;
    check(sets.length <= 4, 'throttled process count (${sets.length})');
    check(sets.last == 25, 'final coalesced value flushed (${sets.last})');
    check(current == 25, 'final value applied');
    check(fake.sets.every((c) => c[5] == 'backlight:ktz8866-backlight'),
        'set label stays backlight');
    check(fake.commands.first.length == 3 &&
        isStatus(fake.commands.first) &&
        fake.commands.first[2] == 'backlight:ktz8866-backlight',
        'fresh percent targets panel explicitly');
    check(fake.commands.every((c) =>
        !c.contains('leds:lenovo:white:kbd_backlight') &&
        !(c.length >= 4 && c[3] == 'status')),
        'never trusts DMS current device');
    check(fake.maxActive == 1, 'single command in flight');
    c.dispose();
  }

  // A reply naming a different backlight device stops before any set.
  {
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) return okStatus(20, 'backlight:other');
      return okSet(int.parse(args[4]), args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    c.beginGesture();
    await wait(5);
    c.dragBy(0.01);
    c.endGesture();
    await wait(20);
    check(fake.sets.isEmpty, 'mismatched device status aborts before set');
    c.dispose();
  }

  // Failure text with exitCode 0 must abort; no retries; next gesture retries fresh.
  {
    var current = 30;
    var badReply = true;
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) return okStatus(current);
      final pct = int.parse(args[4]);
      if (badReply) {
        return const DuxCommandResult(0, 'Unknown method: brightness set\n', '');
      }
      current = pct;
      return okSet(pct, args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    c.beginGesture();
    await wait(10);
    for (var i = 0; i < 10; i++) {
      c.dragBy(0.01);
      await wait(2);
    }
    c.endGesture();
    await wait(40);
    check(fake.sets.length == 1, 'exit0 failure text stops gesture (${fake.sets.length})');
    check(current == 30, 'failed set did not change value');
    badReply = false;
    fake.commands.clear();
    c.beginGesture();
    await wait(10);
    check(fake.statuses == 1, 'next gesture rereads status');
    c.dragBy(0.05);
    c.endGesture();
    await wait(30);
    check(fake.setPercents.length == 1 && fake.setPercents.last == 35,
        'next gesture applies after fresh status');
    c.dispose();
  }

  // Complete success line must match percent and device exactly.
  {
    var current = 20;
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) return okStatus(current);
      final pct = int.parse(args[4]);
      if (pct == 21) {
        return DuxCommandResult(0, 'Brightness set to 22% on ${args[5]}\n', '');
      }
      if (pct == 22) {
        return DuxCommandResult(0, 'Brightness set to 22% on backlight:other\n', '');
      }
      current = pct;
      return okSet(pct, args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    c.beginGesture();
    await wait(8);
    c.dragBy(0.01); // 21, wrong percent reply -> abort
    c.endGesture();
    await wait(20);
    check(fake.setPercents.length == 1 && fake.setPercents.single == 21,
        'mismatched percent success line rejected');
    fake.commands.clear();
    c.beginGesture();
    await wait(8);
    c.dragBy(0.02); // 22, wrong device reply -> abort
    c.endGesture();
    await wait(20);
    check(fake.setPercents.length == 1 &&
        fake.setPercents.single == 22 &&
        current == 20, 'mismatched device success line rejected');
    c.dispose();
  }

  // Quick reversal ends at the latest target.
  {
    var current = 50;
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) return okStatus(current);
      final pct = int.parse(args[4]);
      await wait(10);
      current = pct;
      return okSet(pct, args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    c.beginGesture();
    await wait(8);
    c.dragBy(0.20); // 70
    await wait(2);
    c.dragBy(-0.15); // 55
    c.endGesture();
    await wait(60);
    check(fake.setPercents.last == 55, 'quick reverse latest target (${fake.setPercents})');
    check(current == 55, 'quick reverse applied latest');
    c.dispose();
  }

  // Clamp and pending drag before status response.
  {
    var current = 15;
    late FakeDms fake;
    fake = FakeDms((args) async {
      if (isStatus(args)) return okStatus(current);
      current = int.parse(args[4]);
      return okSet(current, args[5]);
    });
    final c = DuxBrightnessGesture(runner: fake.call);
    c.beginGesture();
    await wait(8);
    c.dragBy(-5.0);
    c.endGesture();
    await wait(20);
    check(fake.setPercents.last == 5, 'lower clamp 5 avoids black');
    c.dragBy(0.1); // ignored after gesture end
    await wait(20);
    check(fake.setPercents.last == 5, 'drag after end ignored');
    c.dispose();

    final gate = Completer<void>();
    final setPercents = <int>[];
    final c2 = DuxBrightnessGesture(runner: (args) async {
      if (isStatus(args)) {
        await gate.future;
        return okStatus(40);
      }
      final pct = int.parse(args[4]);
      setPercents.add(pct);
      return okSet(pct, args[5]);
    });
    c2.beginGesture();
    c2.dragBy(0.10);
    c2.dragBy(-0.02); // net +8% from fresh 40 => 48
    await wait(5);
    check(setPercents.isEmpty, 'no set before fresh status returns');
    gate.complete();
    await wait(10);
    c2.endGesture();
    await wait(20);
    check(setPercents.isNotEmpty && setPercents.last == 48,
        'pending drag applied from fresh base');
    c2.dispose();
  }

  stdout.writeln(_failures == 0 ? 'ALL PASS' : '$_failures FAILURES');
  exit(_failures == 0 ? 0 : 1);
}
