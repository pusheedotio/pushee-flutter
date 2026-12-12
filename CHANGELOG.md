## 1.3.0

- Tags: when the project declared a type for a tag key and a value does not fit it, the server leaves that tag out and lists the key in `rejected_tags`. The SDK now logs those keys as a warning (never the values); the other tags are applied as before.
- The `sdk_version` the SDK reports is 1.3.0.

## 1.2.2

- Android: `firebase-messaging` 26.0.3 (was 26.0.1), `androidx.core:core-ktx` 1.18.0 (was 1.17.0).
- The `sdk_version` the SDK reports is 1.2.2 (1.2.1 still reported 1.2.0).

## 1.2.1

- Inbox: after a sign-in or sign-out while the inbox was loading, the inbox no longer stays on its spinner; it reloads for the new user.

## 1.2.0

* Background action buttons: a push action with a `path`
  (`{"id": "approve", "title": "Approve", "path": "/orders/1/approve"}`)
  is posted by the native layer to the endpoint set with the new
  `Pushee.setActionEndpoint(baseUrl, headers: ...)` without opening the
  app, once the device is unlocked. The credential stays in the Keychain /
  Keystore; the push carries only the path; no redirects are followed.
  Success removes the notification, a failure shows it again. iOS: register
  the category with actions without `.foreground` (add
  `.authenticationRequired`). Android 12+ (`setAuthenticationRequired`);
  older versions, and every action without a path or endpoint, open the app
  as before. Such taps are not reported as `clicked`.
* Android: when the app has no launcher activity, the notification tap
  intent is limited to the app's own package instead of being an implicit
  intent.

## 1.1.0

* Launch URL: a tap on a notification body (not an action button) opens the
  push's launch URL (`pushee.url` / `pushee_url`) through the system, http(s)
  in the browser or the app that claims it, other schemes as a deep link.
  `javascript:`, `data:`, `file:` and unparsable URLs are logged and skipped.
  New option `Pushee.init(openLaunchUrl: true)` (pass false to handle it
  yourself) and new field `PusheeNotification.launchUrl`. `clicked` is
  reported as before.
* Android: `pushee_url` is no longer stripped from `PusheeNotification.data`.
* Silent push: new field `PusheeNotification.silent`. Silent pushes show
  nothing and arrive in `Pushee.onNotificationReceived` with their data;
  on iOS through `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
  (needs the Remote notifications background mode; not reported as
  `received`, as before), on Android through `onMessageReceived`.
* Android: notifications the SDK renders (foreground) get the large icon
  (`pushee_large_icon`: drawable name or https image), the group
  (`pushee_group`) and a summary notification (`pushee_group_summary`) once
  the group shows more than one notification.
* iOS badge increment: the Notification Service Extension applies
  `pushee.badge_increment` to a count shared with the app through the App
  Group named by `PusheeAppGroup` (never below 0) and records `aps.badge`.
  New `Pushee.setBadgeCount(int)` sets the app icon badge and that count
  (no-op on Android). Update your copy of `NotificationService.swift`.

## 1.0.0

* First public release on pub.dev.
* **Breaking:** removed the base URL option (`Pushee.init(appKey, baseUrl:)`,
  `PusheeClient(baseUrl:)`, `PusheeApi(baseUrl:)`); the SDK always talks to
  https://pushee.io.

## 0.2.0

* Message Center (inbox): `Pushee.inbox` (`PusheeInboxController`: `list`,
  `fetchUnreadCount`, `markRead`, `markUnread`, `markAllRead`, `delete`,
  plus observable `messages` / `unreadCount` / `unreadCountListenable`,
  refreshed on resume and on a foreground push) and the drop-in
  `PusheeInbox` widget (pull to refresh, infinite scroll, tap to open and
  mark read, swipe to delete, mark all read, empty / error / loading
  states, `itemBuilder` and `PusheeInboxStrings` for customization). Uses
  `/api/v1/sdk/devices/{id}/inbox`; retried like the other device calls
  but never queued.
* **Breaking:** `Pushee.trackEvent(notificationId, type, action:)` is now
  `Pushee.trackNotificationEvent(notificationId, type, action:)`. Dart has
  no overloading, and `trackEvent` is now the custom-event call (the same
  name as in the Swift and React Native SDKs).
* `Pushee.trackEvent(name, properties: {...}, value: ...)`: custom app events
  (`POST /api/v1/sdk/devices/{id}/events`). Validated when tracked (invalid
  input throws `ArgumentError`, nothing is queued), queued and persisted
  until the device is registered (at most 200, dropped after 24 hours),
  sent in batches of up to 50. Events tracked within 24 hours after a
  notification open carry that notification id. A 422 drops the batch
  (logged once); 401 / 429 / 5xx as for the other device routes.
* iOS Live Activities: `Pushee.enterLiveActivity`, `exitLiveActivity`,
  `setPushToStartToken`, `removePushToStartToken` (validated, queued and
  retried like tags) and `setupDefaultLiveActivities()` (iOS 16.1+: observes
  ActivityKit for `PusheeLiveActivityAttributes` and registers its tokens).
  Android throws `PusheeUnsupportedPlatformException` (`unsupported_platform`).
* Registration sends `app_version`, `os_version` and `device_model` (from the
  native layer: `CFBundleShortVersionString` / `versionName`,
  `UIDevice.systemVersion` / `Build.VERSION.RELEASE`, the `utsname` machine
  identifier / `Build.MODEL`). Empty values and values outside the server's
  format are left out instead of failing the registration with 422.
* The iOS Notification Service Extension template reports nothing after
  `setConsentGiven(false)`.
* In-app messages: `Pushee.inAppMessages` (`addTrigger`, `removeTrigger`,
  `clearTriggers`, `triggerEvent`, `pause`, `resume`, `setClickListener`,
  `setDeepLinkHandler`) and `PusheeInAppMessageHost` for `MaterialApp.builder`
  (modal, banner_top, banner_bottom, fullscreen, card; light / dark colors).
  Fetch at session start with `ETag` / `If-None-Match` and an offline cache,
  local evaluation of triggers, frequency, schedule and priority;
  `impression` / `click` / `dismiss` events through the persisted queue.
* `PusheePlatform.openUrl` (Android `Intent.ACTION_VIEW`, iOS
  `UIApplication.open`) for in-app `open_url` and `deep_link` buttons.
* `Pushee.init(..., consentRequired: true)` and `Pushee.setConsentGiven(bool)`
  (persisted): no request and no stored device secret until consent;
  `login`, `logout`, `setTags`, `removeTags` are kept in memory and replayed,
  events are dropped. Revoking stops all further requests; the device secret
  is kept.
* `Pushee.setPushEnabled(bool)` / `Pushee.pushEnabled`: user-level opt-out,
  sent as `notifications_enabled = permission && pushEnabled`.
* `Pushee.hasPermission()`: the notification permission state without a
  prompt.
* `Pushee.setForegroundPresentationHandler(...)`: decide whether a push that
  arrives in the foreground is shown (iOS `willPresent`, Android SDK
  rendering); shows after a 3 s timeout, on error or without a handler.
  `received` is reported either way.
* Android: the foreground renderer uses the push's `channel_id`
  (`android_channel_id`) when that channel exists, else the previous
  fallback.

## 0.1.0

* First version: device registration with a client-generated device secret
  (Keychain / Keystore-backed storage), identity (`login` / `logout` with
  `identity_hash`), tags, `received` / `clicked` events, offline queue with
  backoff, 402 / 429 / 401 handling per docs/sdk-contract.md.
* iOS: APNs token, `UNUserNotificationCenter` delegate, Notification Service
  Extension template (image, action buttons, `received`).
* Android: `FirebaseMessagingService` with notification rendering (image,
  action buttons), token refresh, launch-intent taps.
