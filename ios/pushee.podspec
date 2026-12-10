Pod::Spec.new do |s|
  s.name             = 'pushee'
  s.version          = '1.2.2'
  s.summary          = 'Pushee push notifications for Flutter (iOS layer).'
  s.description      = <<-DESC
APNs token, notification permission, UNUserNotificationCenter delegate and
Keychain storage for the Pushee Flutter plugin. The Dart layer owns HTTP.
                       DESC
  s.homepage         = 'https://pushee.io/docs/quickstart-flutter'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'Pixel & Process UG (haftungsbeschränkt)' => 'info@pixelandprocess.de' }
  s.source           = { :path => '.' }
  s.source_files     = 'pushee/Sources/pushee/**/*.swift'
  s.resource_bundles = { 'pushee_privacy' => ['pushee/Sources/pushee/PrivacyInfo.xcprivacy'] }
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  s.frameworks = 'UserNotifications', 'Security'
  # Live Activities (iOS 16.1+); weak so the plugin still loads on iOS 15.
  s.weak_frameworks = 'ActivityKit'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
