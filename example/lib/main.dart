import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pushee/pushee.dart';

// flutter run --dart-define=PUSHEE_APP_KEY=pk_...
const appKey = String.fromEnvironment('PUSHEE_APP_KEY');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (appKey.isNotEmpty) {
    await Pushee.init(
      appKey,
      logLevel: PusheeLogLevel.debug,
      // Ask your backend for a fresh hash when the server says the signed-in
      // user's external id is not verified. Never compute it in the app.
      identityHashProvider: (externalId) async => null,
    );
  }
  runApp(const ExampleApp());
}

class ExampleApp extends StatefulWidget {
  const ExampleApp({super.key});

  @override
  State<ExampleApp> createState() => _ExampleAppState();
}

class _ExampleAppState extends State<ExampleApp> {
  final _log = <String>[];
  final _externalId = TextEditingController(text: 'user-42');
  final _subscriptions = <StreamSubscription<Object?>>[];
  bool? _enabled;

  bool get _configured => appKey.isNotEmpty;

  @override
  void initState() {
    super.initState();
    if (!_configured) return;
    _subscriptions
      ..add(Pushee.onRegistered.listen((r) => _add(
          'registered ${r.created ? '(new)' : ''} verified=${r.identity.verified}')))
      ..add(Pushee.onNotificationReceived
          .listen((n) => _add('received ${n.id}: ${n.title}')))
      ..add(Pushee.onNotificationOpened.listen((n) => _add(
          'opened ${n.id} action=${n.actionId} deep_link=${n.data['deep_link']}')));
  }

  @override
  void dispose() {
    for (final s in _subscriptions) {
      s.cancel();
    }
    _externalId.dispose();
    super.dispose();
  }

  void _add(String line) => setState(() => _log.insert(0, line));

  Future<void> _run(String label, Future<void> Function() action) async {
    try {
      await action();
      _add(label);
    } catch (e) {
      _add('$label failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      builder: (context, child) => PusheeInAppMessageHost(child: child!),
      home: Scaffold(
        appBar: AppBar(title: const Text('Pushee example')),
        body: !_configured
            ? const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Run with --dart-define=PUSHEE_APP_KEY=pk_...'),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text('Subscriber: ${Pushee.subscriberId ?? '(not registered yet)'}'),
                  Text('Notifications enabled: ${_enabled ?? '?'}'),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () async {
                      final enabled = await Pushee.requestPermission();
                      setState(() => _enabled = enabled);
                    },
                    child: const Text('Request permission'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _externalId,
                    decoration: const InputDecoration(labelText: 'External id'),
                  ),
                  Row(children: [
                    TextButton(
                      onPressed: () => _run('login',
                          () => Pushee.login(_externalId.text)),
                      child: const Text('Login'),
                    ),
                    TextButton(
                      onPressed: () => _run('logout',
                          () => Pushee.logout(removeTags: ['plan'])),
                      child: const Text('Logout'),
                    ),
                    TextButton(
                      onPressed: () => _run('tags set',
                          () => Pushee.setTags({'plan': 'pro', 'level': 7})),
                      child: const Text('Set tags'),
                    ),
                  ]),
                  const Divider(),
                  for (final line in _log) Text(line),
                ],
              ),
      ),
    );
  }
}
