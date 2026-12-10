# pushee (Flutter)

[![CI](https://github.com/pusheedotio/pushee-flutter/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/pusheedotio/pushee-flutter/actions/workflows/ci.yml)

Push notifications for Flutter apps through [Pushee](https://pushee.io): device registration, user identity (with identity verification), tags, delivery and tap events, and rich pushes (image, action buttons) on iOS (APNs) and Android (FCM).

**Pushee replaces `firebase_messaging` for push handling.** The SDK owns the iOS notification delegate and the Android `FirebaseMessagingService`. Remove `firebase_messaging` (you may keep `firebase_core` for other Firebase products); with both installed only one of them receives pushes. On iOS, Pushee talks to APNs directly and does not need Firebase at all.

- Dart layer: all HTTP to the Pushee API, the offline queue and the retry rules.
- iOS layer (Swift): APNs token, permission, `UNUserNotificationCenter` delegate, Keychain; plus a Notification Service Extension template for images, buttons and `received`.
- Android layer (Kotlin): `FirebaseMessagingService`, notification rendering with image and action buttons, token refresh, Keystore-backed storage.

Requirements: Flutter 3.32+ (Dart 3.8+), iOS 15+, Android 7.0+ (API 24), a Pushee project, and for Android a Firebase project.

## Quickstart: first push in 10 minutes

### 1. Pushee dashboard (2 minutes)

1. Create a project. Copy its **public app key** (`pk_...`). It ships in the app; it is not a secret.
2. Add an **iOS app** with your bundle id and an **APNs auth key**: in the Apple Developer account, Keys, create a key with "Apple Push Notifications service (APNs)", download the `.p8`, and enter it with its Key ID and your Team ID.
3. Add an **Android app** with your application id and the **FCM service account JSON** (Firebase console, Project settings, Service accounts, Generate new private key).
4. Create a **REST key** (`sk_...`) for your server. Never put it in the app.

### 2. Install (1 minute)

```yaml
dependencies:
  pushee: ^1.2.0
```

Remove `firebase_messaging` from `pubspec.yaml` if it is there.

### 3. Android: google-services.json (3 minutes)

1. Firebase console, your project, add an Android app with the **same application id**, download **`google-services.json`** and put it in `android/app/`. Without it the SDK logs "Firebase is not configured" and cannot get a token.
2. Apply the Google services Gradle plugin.

   `android/settings.gradle.kts`:
   ```kotlin
   plugins {
       // ...
       id("com.google.gms.google-services") version "4.4.4" apply false
   }
   ```
   `android/app/build.gradle.kts`:
   ```kotlin
   plugins {
       id("com.android.application")
       id("com.google.gms.google-services")
       id("dev.flutter.flutter-gradle-plugin")
   }
   ```
3. Keep the device secret out of backups (it must not be restored onto another phone). Add to `<application>` in `android/app/src/main/AndroidManifest.xml`:
   ```xml
   android:dataExtractionRules="@xml/data_extraction_rules"
   android:fullBackupContent="@xml/backup_rules"
   ```
   and copy [`example/android/app/src/main/res/xml/`](example/android/app/src/main/res/xml/) (both files exclude `sharedpref/pushee_secure.xml`). If you already have backup rules, add the `exclude` lines to yours. (Even without this, a restored copy cannot be decrypted on another phone, because the Keystore key is not backed up; the rules just keep the dead copy out.)
4. Optional: the plugin declares a default notification channel (`pushee_default`, "Notifications") and a monochrome bell icon for notifications FCM shows in the background. To use your own, override in your manifest:
   ```xml
   <meta-data tools:replace="android:resource"
       android:name="com.google.firebase.messaging.default_notification_icon"
       android:resource="@drawable/ic_stat_notification" />
   ```

The plugin adds the `POST_NOTIFICATIONS` and `INTERNET` permissions itself.

### 4. iOS: APNs (2 minutes)

1. Xcode, Runner target, Signing & Capabilities: add **Push Notifications**. (No Background Modes needed: Pushee sends alert pushes, not silent ones.)
2. `ios/Podfile`: `platform :ios, '15.0'`.
3. Install the notification delegate before launch finishes, so the tap that launched the app is not lost. `ios/Runner/AppDelegate.swift`:
   ```swift
   import pushee

   override func application(_ application: UIApplication,
       didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
     PusheePlugin.configure()
     return super.application(application, didFinishLaunchingWithOptions: launchOptions)
   }
   ```

Images and action buttons on iOS need the extension target from [Rich push on iOS](#rich-push-on-ios); plain pushes work without it.

### 5. Dart (1 minute)

```dart
import 'package:pushee/pushee.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Pushee.init('pk_your_app_key');
  runApp(const MyApp());
}

// Somewhere sensible (onboarding), not necessarily at launch:
final enabled = await Pushee.requestPermission();

Pushee.onNotificationOpened.listen((n) {
  final link = n.data['deep_link'];      // your own data keys
  if (n.actionId == 'track') { /* a button was tapped */ }
});
```

### 6. Send the first push (1 minute)

Run the app on a **real device**, wait for "Device registered." in the log (`logLevel: PusheeLogLevel.info`), and send from your server or a terminal:

```bash
curl -X POST https://pushee.io/api/v1/notifications \
  -H 'Authorization: Bearer sk_your_rest_key' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json' \
  -d '{"title":"Hello from Pushee","body":"It works.","subscriber_ids":["<Pushee.subscriberId>"]}'
```

`"all": true` instead of `subscriber_ids` sends to every device of the project.

## API

| Call | What it does |
| --- | --- |
| `Pushee.init(appKey, identityHashProvider:, apnsEnvironment:, logLevel:, onLog:, consentRequired: false, openLaunchUrl: true)` | Generates and stores the device secret on first launch, registers at every launch and every token change. Registration also sends `app_version` (iOS `CFBundleShortVersionString`, Android `versionName`), `os_version` and `device_model` (iOS machine identifier such as `iPhone15,2`, Android `Build.MODEL`); a value that is empty or outside the server's format is left out. With `consentRequired: true` it waits for `setConsentGiven(true)`; see [Privacy consent](#privacy-consent). `openLaunchUrl`: see [Launch URL, silent push, badge](#launch-url-silent-push-badge). |
| `Pushee.setConsentGiven(bool)` | Records the user's privacy consent (persisted). Only matters with `consentRequired: true`. |
| `Pushee.requestPermission()` | System prompt (iOS; Android 13+). Returns whether notifications are enabled. The device is registered either way, with `notifications_enabled: false` until granted. |
| `Pushee.hasPermission()` | `Future<bool>`: the same permission state, without prompting (iOS: authorized, provisional or ephemeral; Android: notifications enabled and, on 13+, `POST_NOTIFICATIONS` granted). |
| `Pushee.setPushEnabled(bool)` / `Pushee.pushEnabled` | User-level opt-out inside your app (persisted, default `true`). Registration sends `notifications_enabled = permission && pushEnabled`; a change registers again at once. The device keeps its identity and tags while opted out. |
| `Pushee.setForegroundPresentationHandler((n) => bool)` | Decides whether a push that arrives in the foreground is shown (return `false` to hide it, for example when the app already shows the same content live). `null` removes it. See [Foreground presentation](#foreground-presentation). |
| `Pushee.login(externalId, identityHash: ...)` | Sets your user id on this device after your app's login. |
| `Pushee.logout(removeTags: [...])` | Clears it (and the listed tags). The device stays registered. |
| `Pushee.setTags({...})` / `Pushee.removeTags([...])` | Merges tags. Values: `String` (max 256), `num`, `bool`; `null` removes. Max 100 per device; keys `[A-Za-z0-9_.:-]{1,64}`, not starting with `pushee_`. Invalid input throws `ArgumentError`. |
| `Pushee.trackNotificationEvent(id, PusheeEventType.opened)` | Reports a notification event yourself. `received` and `clicked` are reported automatically. |
| `Pushee.trackEvent(name, properties: {...}, value: ...)` | Tracks a custom app event (a purchase, a level up). Queued and sent in batches; see [Custom events](#custom-events). Invalid input throws `ArgumentError`. |
| `Pushee.enterLiveActivity(id, type, token)` / `Pushee.exitLiveActivity(id)` | iOS Live Activities: registers / removes a running activity's update token. See [Live Activities](#live-activities-ios). |
| `Pushee.setPushToStartToken(type, token)` / `Pushee.removePushToStartToken(type)` / `Pushee.setupDefaultLiveActivities()` | iOS push-to-start tokens (17.2+) and automatic registration for the default attributes type. |
| `Pushee.onNotificationReceived` | Pushes that arrived in the foreground (and on Android, those the SDK displayed), and silent pushes (`silent: true`). |
| `Pushee.onNotificationOpened` | Taps, with `actionId` for buttons and `launchUrl` when the push has one. Events are kept until the first listener subscribes. |
| `Pushee.setBadgeCount(int)` | iOS: sets the app icon badge and the count the extension adds `increment` badges to. No-op on Android. |
| `Pushee.onRegistered` / `Pushee.subscriberId` | Registration results; the subscriber id your backend can target. |
| `Pushee.inAppMessages` | In-app messages (modal, banners, full screen, card) configured in the dashboard: triggers, events, pause / resume, click listener. Render them with `PusheeInAppMessageHost`; see [In-app messages](#in-app-messages). |

### In-app messages

In-app messages are shown inside the running app; they need no push permission. Add the host once, in `MaterialApp.builder`, so messages cover every route (without a host nothing is shown or counted):

```dart
MaterialApp(
  builder: (context, child) => PusheeInAppMessageHost(child: child!),
  home: const HomePage(),
);
```

```dart
final iam = Pushee.inAppMessages;
iam.addTrigger('level', 5);          // `trigger` conditions; memory only
iam.removeTrigger('level');
iam.clearTriggers();
iam.triggerEvent('checkout_done');   // `event` conditions; local only, nothing is sent
iam.pause();                         // nothing is shown until resume()
iam.resume();
iam.setClickListener((click) => analytics.log(click.messageId, click.buttonId));
iam.setDeepLinkHandler((url) { router.go(url.path); return true; });
```

- **Sessions:** a session starts at the first foreground of the process, and again after at least 30 minutes in the background (`hidden` / `paused`; `inactive` does not count). At session start the SDK fetches the list (at most once a minute, `If-None-Match` with the cached `ETag`, `language` = the device locale) and evaluates `session_start` messages. Offline, on 5xx or 429 it uses the cached list (secure storage, survives restarts); a 401 registers again once and retries once.
- **Evaluation** runs at session start, on every `triggerEvent`, every trigger change, when a `session_time` threshold is reached, and when the app comes back to the foreground. One message at a time, highest `priority` first (ties: smallest id); schedule window and frequency (`once`, `every_session`, `interval`, `max_times`, with the larger of the local and the server count) are checked on the device. Messages with a layout, trigger, frequency or action type this SDK version does not know are skipped.
- **Buttons:** `dismiss`, `open_url` (opened outside the app), `deep_link` (your `setDeepLinkHandler` first; when it is unset or returns `false` the URL goes to the OS, which routes your own scheme and universal / app links back to the app), `request_push_permission`, `set_tag` (like `setTags`), `track_event` (a local `triggerEvent`). The click listener runs before the action; every action closes the message.
- **Events:** `impression` when shown, `click` with the button id, `dismiss` for the close button, a tap outside a modal or card, a swipe on a banner and `dismiss_after_seconds` (banners). They go through the same persisted queue as push events and are dropped after an hour.
- `dark_colors` are used when the system is in dark mode. The host sits above the Navigator, so it brings its own `Material` and uses no tooltips.
- With `consentRequired` and no consent nothing is fetched, shown or reported.

### Privacy consent

```dart
await Pushee.init('pk_...', consentRequired: true);
await Pushee.login(userId);              // kept until consent
// later, from your consent dialog:
await Pushee.setConsentGiven(true);      // persisted; registers now
```

- Until consent is given (now or on an earlier launch) the SDK makes **no request** to Pushee and stores nothing it would send: no device secret, no device id, no registration, no queued requests. It does not initialise the native push layer either, so it does not ask iOS for an APNs token or Firebase for an FCM token. (Firebase itself may still create an FCM token at app start; disable that with `firebase_messaging_auto_init_enabled` = `false` in the manifest if your consent covers it. `requestPermission()` before consent shows the prompt; on iOS that also lets iOS fetch an APNs token from Apple.)
- **Queued:** `login`, `logout`, `setTags` and `removeTags` are kept in memory (at most 200 calls) and replayed in order once consent is given. They are lost if the app is killed before that. Invalid input still throws at once.
- **Dropped:** events (`trackEvent`, `trackNotificationEvent`, and the automatic `received` / `clicked`). Taps and foreground pushes still reach `onNotificationOpened` / `onNotificationReceived`, and the presentation handler works.
- **Revoking** (`setConsentGiven(false)` after consent): every further request stops at once (registration, foreground refreshes, token changes, the queue); calls made afterwards are queued in memory as before consent. Nothing is deleted on the server: there is no device-side delete endpoint. If you need erasure, have **your backend** call `DELETE /api/v1/subscribers/{id}` with the REST key (send it `Pushee.subscriberId` before revoking). Consent given again resumes with the same device.
- **Erasing the data on the server** (GDPR) is done by **your backend** with the REST key: `DELETE /api/v1/users/{external_id}` removes all devices of a user (asynchronous), `DELETE /api/v1/subscribers/{id}` removes one device (send your backend `Pushee.subscriberId` before revoking).
- The local **device secret is kept** on revoke. Deleting it would not erase anything on the server, and a new secret for a push token the server knows is locked out for good on iOS (sdk-contract.md rule 3); after a server-side delete the kept secret simply registers a new subscriber. Remove it by uninstalling the app.
- On iOS the Notification Service Extension template reports nothing after a revoke either.
- `setPushEnabled` and the consent decision are stored locally (secure storage) before consent; neither is sent until a registration happens.

### Foreground presentation

```dart
Pushee.setForegroundPresentationHandler(
    (n) => !liveFeed.isShowing(n.data['flight_id']));
```

The native layer asks the handler for every push that arrives while the app is in the foreground (iOS `willPresent`; Android when the SDK renders the push itself) and waits about **3 seconds**. It shows the push on timeout, when the handler throws, when no handler is set or when Flutter is not running (the Dart side gives up after 2.5 s). Hidden pushes are still reported as `received` and still arrive in `onNotificationReceived`.

### Launch URL, silent push, badge

- **Launch URL.** A tap on the notification body (not on an action button) opens the push's launch URL through the system: `http(s)` in the browser or the app that claims the link, other schemes as a deep link. `javascript:`, `data:`, `file:` and unparsable values are logged and skipped. `PusheeNotification.launchUrl` carries it (on Android it also stays in `data['pushee_url']`); `Pushee.init(appKey, openLaunchUrl: false)` leaves opening it to your `onNotificationOpened` listener. `clicked` is reported either way.
- **Silent push.** Nothing is shown; the push arrives in `onNotificationReceived` with `silent: true` and its `data`. iOS needs the **Background Modes > Remote notifications** capability; iOS throttles background pushes and may drop them.
- **Android large icon and group.** For pushes the SDK renders itself (foreground), the large icon (a drawable name of your app or an https image) and the group are applied; once a group shows more than one notification a summary with the group's summary text is posted.
- **Badge increment (iOS).** The Notification Service Extension adds `increment` badges to a count it shares with the app. Add an **App Group** to both the Runner and the extension target and name it in **both** `Info.plist` files:
  ```xml
  <key>PusheeAppGroup</key>
  <string>group.com.acme.app</string>
  ```
  Call `Pushee.setBadgeCount(0)` when the user has seen what the badge counted.

### Live Activities (iOS)

Your backend starts, updates and ends Live Activities through the Pushee API by **activity id**; the app tells Pushee which device holds which activity. Either register tokens yourself:

```dart
// From your own ActivityKit code (via a platform channel), tokens as lowercase hex:
await Pushee.enterLiveActivity('order-42', 'DeliveryAttributes', updateTokenHex);
await Pushee.exitLiveActivity('order-42');                 // when it ended
await Pushee.setPushToStartToken('DeliveryAttributes', startTokenHex); // iOS 17.2+
await Pushee.removePushToStartToken('DeliveryAttributes');
```

or use the built-in attributes type and let the plugin observe ActivityKit:

```dart
await Pushee.setupDefaultLiveActivities(); // once per launch, iOS 16.1+
```

This registers the push-to-start token of `PusheeLiveActivityAttributes` (iOS 17.2+) and the update token of every activity of that type that carries a Pushee activity id (`pushee.activity_id`, which Pushee sets on activities it starts with a push), and removes them when they end. Your widget extension draws the activity with the same type: link the Swift package's `PusheeLiveActivities` library ([pushee-swift](https://github.com/pusheedotio/pushee-swift)) or copy [`ios/pushee/Sources/pushee/PusheeLiveActivityAttributes.swift`](ios/pushee/Sources/pushee/PusheeLiveActivityAttributes.swift) into it; name and shape must not change.

- Activity id `[A-Za-z0-9._:-]{1,128}`, type `[A-Za-z_][A-Za-z0-9_.]{0,127}` (the Swift struct name), token 16 to 400 hex characters; invalid input throws `ArgumentError`.
- The calls are queued and retried like tags (only the latest change per activity id / type is kept) and wait for consent like `setTags`.
- Android: every call throws `PusheeUnsupportedPlatformException` (code `unsupported_platform`), as does `setupDefaultLiveActivities()` before iOS 16.1.

### Identity verification

If the project has an identity secret, your **server** computes `identity_hash = hex(HMAC-SHA256(secret, externalId))` for the signed-in user (server snippets: <https://pushee.io/docs/sdk-node#identity-hash>) and the app passes it to `login`. When the server later says the device is not verified (for example after a secret rotation), the SDK calls your `identityHashProvider` once per launch for a fresh hash:

```dart
await Pushee.init('pk_...',
    identityHashProvider: (externalId) => myApi.fetchPusheeHash(externalId));
```

A rejected hash (422) asks the provider once more, then gives up; it is never retried unchanged.

### What happens on errors

- Offline, timeouts, 5xx: exponential backoff with jitter (about 1 s, 2 s, 4 s ... up to 5 minutes), 8 attempts per trigger, then again at the next foreground or token change. Identity, tags and events are queued (persisted in secure storage); events older than an hour are dropped.
- 429: waits at least `Retry-After`, then backs off.
- 402 `subscriber_limit_reached` (the organization's plan is full, new devices only): logged once at error level, no registration for this device for an hour. Known devices are not affected.
- 401 on identity, tags, events or custom events: registers again (that reactivates a deactivated device) and retries once.
- 401 on registration: the push token is bound to a device secret this installation no longer has. On Android the SDK deletes the FCM token and registers the new one (once per launch). **On iOS there is no way out** until the OS issues a new APNs token, or until someone deletes the subscriber in the dashboard / with `DELETE /api/v1/subscribers/{id}`. The SDK never regenerates the secret for a known token.
- 404 (app id not in the project), 422 and other 4xx: logged, not retried.
- Logs never contain the device secret, the push token, the app key or an identity hash.

### Events

| Situation | Event |
| --- | --- |
| iOS, push arrives in the foreground | `received` (Dart) |
| iOS, push with image or buttons arrives while the app is not in the foreground | `received` from the Notification Service Extension |
| iOS, plain push arrives in the background | none (iOS does not wake the app) |
| Android, push arrives in the foreground | `received`; the SDK shows the notification (image, buttons) |
| Android, push arrives in the background | none (Android does not run the app for it); FCM shows it **without action buttons** (a push with a background action is data-only, so the SDK shows it with its buttons). A tap still reports `clicked`, which also counts the push as received and opened |
| Tap on the notification | `clicked` |
| Tap on an action button | `clicked` with `action` |

### Custom events

```dart
await Pushee.trackEvent('purchase',
    properties: {'sku': 'A-1', 'price': 9.99, 'gift': false}, value: 9.99);
await Pushee.trackEvent('level_up');
```

- **Name:** 1 to 64 characters from `[A-Za-z0-9_.:-]`, case sensitive, not starting with `pushee_` (any case).
- **Properties** (optional): a flat map of at most 20 keys (same charset as the name); values `String` (at most 256 characters), `num`, `bool` or `null`. No lists or maps.
- **Value** (optional): a finite number between -1e9 and 1e9, for example a revenue amount.
- Invalid input throws `ArgumentError` at once and is never queued.
- Events wait in the persisted queue until the device is registered, then go out in batches of up to 50 (`POST /api/v1/sdk/devices/{id}/events`). At most 200 are queued (the oldest are dropped first) and queued events older than 24 hours are dropped. The server stamps the time when it receives them.
- Retries follow [What happens on errors](#what-happens-on-errors). A 422 rejects the whole batch: it is logged once and dropped, not retried.
- **Attribution:** an event tracked within 24 hours after the user opened a Pushee notification (a tap, or `trackNotificationEvent(id, PusheeEventType.opened / clicked)`) carries that notification's id, so the dashboard can attribute it. The last open is remembered across launches; the server checks the window again.

### Message Center (inbox)

Notifications sent with `"inbox": true` also land in a persistent inbox. Its owner is the signed-in user when their external id is identity-verified (all their devices share one inbox), otherwise this device.

```dart
// Drop-in UI (Material). Defaults to Pushee.inbox.
Scaffold(
  appBar: AppBar(title: const Text('Inbox')),
  body: PusheeInbox(
    onSelect: (message) {
      final link = message.deepLink; // data['deep_link']; you decide where to go
      if (link != null) openDeepLink(link);
    },
  ),
);

// Your own rows (refresh, paging, swipe to delete and tap handling stay).
PusheeInbox(
  itemBuilder: (context, message, onTap) =>
      ListTile(title: Text(message.title), onTap: onTap),
);

// Badge.
ValueListenableBuilder<int>(
  valueListenable: Pushee.inbox.unreadCountListenable,
  builder: (context, count, _) => Badge.count(count: count, isLabelVisible: count > 0),
);

// The calls behind it.
final page = await Pushee.inbox.list(limit: 20, unreadOnly: false); // messages, nextCursor, unreadCount
final more = await Pushee.inbox.list(cursor: page.nextCursor);
final unread = await Pushee.inbox.fetchUnreadCount();
await Pushee.inbox.markRead(message.id);
await Pushee.inbox.markUnread(message.id);
await Pushee.inbox.markAllRead();
await Pushee.inbox.delete(message.id); // an already deleted message is not an error
```

- `PusheeInbox`: unread dot, title, body, relative time and image per row; pull to refresh; the next page loads when the end of the list comes into view; a tap marks the message read and calls `onSelect`; swipe to delete; a "Mark all read" bar (`showMarkAllRead: false` hides it); loading, empty and error states (`emptyBuilder`, `errorBuilder`); screen-reader labels and actions (mark read / unread, delete). Colors come from the `Theme` (light and dark). Texts are in `PusheeInboxStrings` (English defaults); `timeFormatter`, `unreadColor` and `padding` adjust the default rows.
- `PusheeInboxMessage`: `id`, `notificationId`, `title`, `body`, `imageUrl` (https only), `data` (any JSON object), `read`, `readAt`, `createdAt`.
- `PusheeInboxController` (`Pushee.inbox`, a `ChangeNotifier`): `messages`, `unreadCount` / `unreadCountListenable`, `isLoading`, `isLoadingMore`, `hasLoaded`, `hasMore`, `error`; `refresh()` and `loadMore()` never throw (errors go to `error`). `markRead` / `markUnread` / `markAllRead` / `delete` change the state at once and restore it if the call fails. For tests, build one over your own `PusheeInboxSource`.
- The unread count is fetched when `Pushee.inbox` is first used, and refreshed when the app resumes, when a push arrives in the foreground, and after `login` / `logout`.
- The calls need a registered device (`PusheeInboxException` with `PusheeInboxErrorKind.notRegistered` before, also while privacy consent is missing). They are retried like the other device calls (network, 5xx and 429 with backoff, at most 3 attempts; one re-registration on 401) but never queued: a failure throws `PusheeInboxException`. `notFound` means an unknown, deleted or another owner's message (except for `delete`). Opening a message from the inbox does not report a push `opened` event.

## Rich push on iOS

Images and action buttons need a **Notification Service Extension**. The payload has no `aps.category`, so the extension also builds the buttons, and it is the only way to report `received` for pushes that arrive in the background.

1. Xcode: File, New, Target, **Notification Service Extension**, name it `NotificationService`. Deployment target iOS 15.0. "Activate scheme": no.
2. Replace the generated `NotificationService.swift` with [`ios/NotificationServiceExtension/NotificationService.swift`](ios/NotificationServiceExtension/NotificationService.swift) from this package (no pods or packages needed).
3. Share the Keychain: on **both** the Runner and the extension target add the **Keychain Sharing** capability with the same group (for example `com.acme.shared`), and add to **both** `Info.plist` files:
   ```xml
   <key>PusheeKeychainAccessGroup</key>
   <string>$(AppIdentifierPrefix)com.acme.shared</string>
   ```
   The plugin then stores the app key, subscriber id and device secret in that group, and the extension reads them to report `received`. Without the capability the app keeps working (items stay in its default group) but the extension cannot report.
4. If your Podfile has `use_frameworks!` and Xcode complains about a build cycle with the extension, move the "Embed Foundation Extensions" build phase of Runner above "Run Script" (a known Xcode/Flutter quirk).

Action buttons open the app; the tap arrives in `onNotificationOpened` with `actionId`.

### Background action buttons

An action with a `path` runs without opening the app: the SDK posts to your API as the signed-in user once the device is unlocked. Set the endpoint after sign-in and clear it on sign-out:

```dart
await Pushee.setActionEndpoint(Uri.parse('https://api.acme.com/v1'),
    headers: {'Authorization': 'Bearer $token'});
// sign-out
await Pushee.setActionEndpoint(null);
```

A tap on `{"id": "approve", "title": "Approve", "path": "/orders/1/approve"}` sends `POST https://api.acme.com/v1/orders/1/approve` with those headers (https only, the path must be plain `/a/b-c`, no redirects). A 2xx removes the notification; anything else shows it again. The push carries only the path; the headers stay in the Keychain / Keystore.

- iOS: register the push's category (`ios_category`) with actions **without** `.foreground`, with `.authenticationRequired`.
- Android 12+: the button needs the device unlocked. Older versions, actions without a path and apps without an endpoint open the app as before.
- These taps are not reported as `clicked`.

## Not verified on a device

The Dart layer is covered by unit tests (mocked method channel and HTTP client). The native code compiles (`flutter build apk --debug`, `flutter build ios --no-codesign`, the extension typechecks with `swiftc`) but **none of the following has been run on a real device or against real APNs / FCM**:

- Receiving an APNs token through `FlutterAppDelegate` forwarding with the UIScene / implicit-engine app template, and `didFailToRegister` reporting.
- `apns_environment` detection from `embedded.mobileprovision` (debug, TestFlight, App Store, ad-hoc).
- The `UNUserNotificationCenter` delegate: foreground banners, `received` from `willPresent`, taps and action ids from `didReceive`, and the cold-start tap reaching Dart (buffered until Dart listens).
- Keychain items with `AfterFirstUnlockThisDeviceOnly` in a shared access group, read by the extension while the phone is locked; the missing-entitlement fallback.
- The extension: image download and attachment, registering categories from the extension (the first push with a new set of buttons may show without them if iOS reads the categories before the registration lands), `received` within the extension's time budget.
- Android: `PusheeMessagingService` receiving messages and token refreshes, the rendered notification (channel, icon meta-data, BigPictureStyle image, up to 3 action buttons, PendingIntent extras), Android 13+ permission flow, taps on FCM-rendered background notifications delivering `pushee_id` in the launch intent extras, Android 12+ notification trampoline rules.
- 1.1.0 payload options: opening the launch URL on a tap, iOS background pushes through `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` (plugin application delegate) and Android data-only silent pushes, the Android large icon (drawable or https), group and summary notification, and the extension's App Group badge count with `setBadgeCount` (iOS 16 `UNUserNotificationCenter.setBadgeCount`). The extension's badge arithmetic was run with `swiftc` on macOS; the Dart side is unit-tested.
- 1.2.0 background action buttons: the iOS non-foreground action posting from `didReceive` (also after a background launch), `.authenticationRequired`, re-adding the notification on failure; Android `setAuthenticationRequired` buttons, the `PusheeActionReceiver` post and the cancel. The Dart side is unit-tested.
- Android Keystore-backed storage (AES-GCM) across app updates, and the backup exclusion rules.
- `FirebaseMessaging.deleteToken()` + `getToken()` yielding a new token for the 401 recovery.
- The `firebase_messaging` conflict statement (which service wins when both are installed).
- Foreground presentation control: iOS `willPresent` asking Dart over the method channel and hiding the banner with `[]`, its 3 s timeout fallback, and the behaviour when the engine is attached but Dart has not registered the handler yet; Android `PusheeMessagingService` blocking its worker thread for at most 3 s on `shouldPresent` and skipping `PusheeNotificationRenderer.show` while still reporting `received`. Both compile (`flutter build apk --debug`, `flutter build ios --no-codesign`); the Dart side is unit-tested.
- Android foreground rendering using the push's `channel_id` (REST `android_channel_id`) when the app has created that channel, falling back to the manifest default and then `pushee_default`.
- `hasPermission()` reuses the existing native `notificationsEnabled` check (same paths as rule 13 above); not run on a device.
- Live Activities: the ActivityKit observer behind `setupDefaultLiveActivities()` (push-to-start and update token delivery, ended / dismissed states, push-started activities), the weak `ActivityKit` link on iOS 15, and that `PusheeLiveActivityAttributes` here decodes the same as the widget extension's copy. The plugin's Swift sources typecheck with `swiftc` against the iOS SDK; the Dart side is unit-tested.
- That the consent gate also keeps iOS from requesting an APNs token (the plugin still installs its notification delegate at registration, which does not contact Apple), and the effect of Firebase auto-init creating an FCM token before consent.

## Development

```bash
flutter pub get
flutter analyze
flutter test
cd example && flutter build apk --debug && flutter build ios --no-codesign
```

`test/contract_fixtures_test.dart` replays `test/contract/contract-rules.json`, the SDK contract fixtures shared by every Pushee SDK (retry rules, tag and event validation, payload parsing, launch URL safety); the maintainers keep that copy in sync with the API.

Run the example:

```bash
cd example
flutter run --dart-define=PUSHEE_APP_KEY=pk_...
```

The example's ids: Android `dev.pushee.pushee_example`, iOS `dev.pushee.pusheeExample`; add those apps to your Pushee project (and the Android one to Firebase, with its `google-services.json` in `example/android/app/`).

Docs: <https://pushee.io/docs/quickstart-flutter>.
