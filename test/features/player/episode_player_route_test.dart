import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/player/episode_player_route.dart';

void main() {
  testWidgets('reduced motion shows the player without sliding', (
    tester,
  ) async {
    final nav = GlobalKey<NavigatorState>();
    const pageKey = ValueKey('episode');
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: const Scaffold(body: Text('Detail')),
      ),
    );
    nav.currentState!.push(
      EpisodePlayerRoute(builder: (_) => const Scaffold(key: pageKey)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.getTopLeft(find.byKey(pageKey)).dy, 0);
    await tester.pumpAndSettle();
  });
}
