import 'dart:async';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/tailnet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';

MeshStatus _needsLogin([String loginError = '']) => MeshStatus(
  state: MeshState.needsLogin,
  login: loginError.isEmpty
      ? const MeshLoginIdle()
      : MeshLoginFailed(loginError),
);

void main() {
  late CoreMocks mocks;
  late StreamController<MeshStatus?> statuses;
  late ProviderContainer container;

  setUp(() {
    mocks = coreMocks();
    registerFallbackValue(MeshLoginBy.link);
    when(
      () => mocks.api.loginTailnet(by: any(named: 'by')),
    ).thenAnswer((_) async {});
    statuses = StreamController<MeshStatus?>();
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        tailnetStatusProvider.overrideWith((ref) => statuses.stream),
      ],
    );
    // Keep the auto-dispose status stream alive for the whole test.
    container.listen(tailnetStatusProvider, (_, _) {});
  });

  tearDown(() async {
    container.dispose();
    await statuses.close();
  });

  test('signing in with the stored key stops on a fresh login error',
      () async {
    statuses.add(_needsLogin('old refusal'));
    await pumpEventQueue();

    final signIn = container
        .read(tailnetSignInProvider.notifier)
        .signIn(MeshLoginBy.authKey);
    await pumpEventQueue();

    expect(container.read(tailnetSignInProvider), MeshLoginBy.authKey);
    verify(() => mocks.api.loginTailnet(by: MeshLoginBy.authKey)).called(1);

    // The error already on screen is not this attempt's refusal.
    statuses.add(_needsLogin('old refusal'));
    await pumpEventQueue();
    expect(container.read(tailnetSignInProvider), MeshLoginBy.authKey);

    statuses.add(_needsLogin('key refused'));
    await pumpEventQueue();
    expect(container.read(tailnetSignInProvider), isNull);
    await signIn;
  });

  test('signing in with the stored key stops once logged in', () async {
    statuses.add(_needsLogin());
    await pumpEventQueue();

    final signIn = container
        .read(tailnetSignInProvider.notifier)
        .signIn(MeshLoginBy.authKey);
    await pumpEventQueue();
    expect(container.read(tailnetSignInProvider), MeshLoginBy.authKey);

    statuses.add(const MeshStatus(state: MeshState.running));
    await pumpEventQueue();
    expect(container.read(tailnetSignInProvider), isNull);
    await signIn;
  });
}
