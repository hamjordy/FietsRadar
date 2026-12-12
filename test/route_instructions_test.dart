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
}
