import 'package:flutter_test/flutter_test.dart';
import 'package:fietsradar/services/route_service.dart';

void main() {
  group('RouteInstruction', () {
    test('adapts spoken warning stages to cycling speed', () {
      expect(RouteInstruction.guidanceStageForDistance(550, 25), 1);
      expect(RouteInstruction.guidanceStageForDistance(550, 15), 0);
      expect(RouteInstruction.guidanceStageForDistance(350, 15), 1);
      expect(RouteInstruction.guidanceStageForDistance(280, 5), 1);
      expect(RouteInstruction.guidanceStageForDistance(100, 5), 2);
      expect(RouteInstruction.guidanceStageForDistance(30, 5), 3);
      expect(RouteInstruction.guidanceStageForDistance(10, 5), 4);
    });

    test('ignores invalid distances and handles unreliable speed safely', () {
      expect(RouteInstruction.guidanceStageForDistance(double.nan, 20), 0);
      expect(RouteInstruction.guidanceStageForDistance(-1, 20), 0);
      expect(RouteInstruction.guidanceStageForDistance(250, double.nan), 1);
    });

    test('parses BRouter voice hints and sorts them by route position', () {
      final instructions = RouteInstruction.parseAll([
        [18, 5, 0, 120, 90],
        [4, 2, 0, 85, -90],
        ['invalid', 'row'],
      ]);

      expect(instructions, hasLength(2));
      expect(instructions.first.pointIndex, 4);
      expect(instructions.first.label, 'Sla linksaf');
      expect(instructions.first.spokenText, 'Sla linksaf');
      expect(instructions.last.pointIndex, 18);
      expect(instructions.last.label, 'Sla rechtsaf');
    });

    test('rejects voice hints outside the route geometry', () {
      final instructions = RouteInstruction.parseAll(
        [
          [2, 5, 0, 60, 90],
          [8, 2, 0, 60, -90],
        ],
        maxPointIndex: 5,
      );

      expect(instructions, hasLength(1));
      expect(instructions.single.pointIndex, 2);
    });

    test('formats roundabout exit instructions in Dutch', () {
      final instructions = RouteInstruction.parseAll([
        [12, 13, 3, 240, 180],
      ]);

      expect(instructions.single.label, 'Neem de 3e afslag op de rotonde');
      expect(
        instructions.single.spokenText,
        'Neem op de rotonde de 3e afslag',
      );
    });

    test('ignores malformed and unsupported commands', () {
      final instructions = RouteInstruction.parseAll([
        [2, 25, 0, 60, 90],
        [3, 2],
        ['not-a-number', 5, 0, 60, 90],
        // Invalid fields must not be filtered out and shift later values.
        [4, 'invalid', 0, 60, 90],
        [5, 2, 'invalid', 60, 90],
        [6, 2, 0, double.nan, 90],
        [7, 2, 0, double.infinity, 90],
        [8.5, 2, 0, 60, 90],
        [9, 2.5, 0, 60, 90],
        [10, 2, 0, -1, 90],
        [11, 2, -1, 60, 90],
        [12, 2, 21, 60, 90],
        [13, 2, 0, 60, 361],
        [14, 2, 0, 60, -361],
      ]);

      expect(instructions, isEmpty);
    });

    test('uses a safe fallback label for unknown commands', () {
      const instruction = RouteInstruction(
        pointIndex: 1,
        command: 12,
        exitNumber: 0,
        distanceToNextMeters: 80,
        angleDegrees: 0,
      );

      expect(instruction.label, 'Volg de fietsroute');
    });
  });

  group('RouteService route ETA', () {
    test('uses a valid provider duration', () {
      expect(
        RouteService.estimateRouteDuration(
          totalMeters: 15000,
          providerSeconds: 3600,
        ),
        const Duration(seconds: 3600),
      );
    });

    test('falls back for non-finite, negative and implausible durations', () {
      for (final seconds in [
        double.nan,
        double.infinity,
        -1.0,
        7 * 24 * 60 * 60 + 1.0,
      ]) {
        expect(
          RouteService.estimateRouteDuration(
            totalMeters: 15000,
            providerSeconds: seconds,
          ),
          const Duration(minutes: 60),
        );
      }
    });

    test('clamps remaining route ETA to the route bounds', () {
      const duration = Duration(minutes: 80);
      expect(
        RouteService.estimateRemainingRouteDuration(
          totalMeters: 20000,
          remainingMeters: 10000,
          totalDuration: duration,
        ),
        const Duration(minutes: 40),
      );
      expect(
        RouteService.estimateRemainingRouteDuration(
          totalMeters: 20000,
          remainingMeters: 30000,
          totalDuration: duration,
        ),
        duration,
      );
      expect(
        RouteService.estimateRemainingRouteDuration(
          totalMeters: 20000,
          remainingMeters: -100,
          totalDuration: duration,
        ),
        Duration.zero,
      );
    });

    test('returns zero for invalid remaining ETA inputs', () {
      expect(
        RouteService.estimateRemainingRouteDuration(
          totalMeters: double.nan,
          remainingMeters: 10,
          totalDuration: const Duration(minutes: 10),
        ),
        Duration.zero,
      );
      expect(
        RouteService.estimateRemainingRouteDuration(
          totalMeters: 100,
          remainingMeters: double.infinity,
          totalDuration: const Duration(minutes: 10),
        ),
        Duration.zero,
      );
    });

    test('handles invalid route distance safely', () {
      expect(
        RouteService.estimateRouteDuration(
          totalMeters: double.infinity,
          providerSeconds: null,
        ),
        Duration.zero,
      );
    });
  });

  group('RouteService route geometry', () {
    test('converts valid GeoJSON longitude-latitude pairs', () {
      final points = RouteService.parseRoutePoints([
        [5.1, 52.1],
        [5.2, 52.2],
      ]);

      expect(points, hasLength(2));
      expect(points.first.latitude, 52.1);
      expect(points.first.longitude, 5.1);
      expect(points.last.latitude, 52.2);
      expect(points.last.longitude, 5.2);
    });

    test('rejects malformed coordinate pairs', () {
      expect(
        () => RouteService.parseRoutePoints([
          [5.1, 52.1],
          ['bad', 52.2],
        ]),
        throwsA(isA<Exception>()),
      );
    });

    test('rejects non-finite and out-of-range coordinates', () {
      expect(
        () => RouteService.parseRoutePoints([
          [5.1, 52.1],
          [double.nan, 52.2],
        ]),
        throwsA(isA<Exception>()),
      );
      expect(
        () => RouteService.parseRoutePoints([
          [5.1, 52.1],
          [5.2, 91],
        ]),
        throwsA(isA<Exception>()),
      );
    });

    test('rejects route geometry with fewer than two points', () {
      expect(
        () => RouteService.parseRoutePoints([
          [5.1, 52.1],
        ]),
        throwsA(isA<Exception>()),
      );
      expect(
        () => RouteService.parseRoutePoints(null),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('Navigation GPS fix validation', () {
    final now = DateTime.utc(2026, 12, 12, 12);

    test('accepts a recent accurate GPS fix', () {
      expect(isUsableNavigationFix(now.subtract(const Duration(seconds: 3)), 12, now: now), isTrue);
    });

    test('rejects stale and future-dated GPS fixes', () {
      expect(isUsableNavigationFix(now.subtract(const Duration(seconds: 9)), 10, now: now), isFalse);
      expect(isUsableNavigationFix(now.add(const Duration(seconds: 1)), 10, now: now), isFalse);
    });

    test('rejects inaccurate, zero and non-finite accuracy', () {
      for (final accuracy in [56.0, 0.0, -1.0, double.nan, double.infinity]) {
        expect(isUsableNavigationFix(now, accuracy, now: now), isFalse);
      }
    });

    test('supports a stricter accuracy limit for rerouting', () {
      expect(isUsableNavigationFix(now, 40, now: now, maxAccuracy: 35), isFalse);
      expect(isUsableNavigationFix(now, 30, now: now, maxAccuracy: 35), isTrue);
    });

    test('rejects duplicate and out-of-order GPS updates', () {
      final previous = now.subtract(const Duration(seconds: 2));
      expect(
        isNewerUsableNavigationFix(previous, 8, previousTimestamp: previous, now: now),
        isFalse,
      );
      expect(
        isNewerUsableNavigationFix(
          previous.subtract(const Duration(seconds: 1)),
          8,
          previousTimestamp: previous,
          now: now,
        ),
        isFalse,
      );
      expect(
        isNewerUsableNavigationFix(
          now.subtract(const Duration(seconds: 1)),
          8,
          previousTimestamp: previous,
          now: now,
        ),
        isTrue,
      );
    });

    test('rejects GPS fixes that are too old or too inaccurate for map tracking', () {
      expect(
        isNewerUsableNavigationFix(
          now.subtract(const Duration(seconds: 16)),
          8,
          now: now,
        ),
        isFalse,
      );
      expect(
        isNewerUsableNavigationFix(now, 101, now: now),
        isFalse,
      );
    });
  });
}
