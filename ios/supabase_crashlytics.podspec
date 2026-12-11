Pod::Spec.new do |s|
  s.name             = 'supabase_crashlytics'
  s.version          = '0.1.0'
  s.summary          = 'Native crash handlers for supabase_crashlytics.'
  s.homepage         = 'https://github.com/Franklyn-R-Silva/supabase_crashlytics'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Franklyn R. Silva' => 'https://devfrs.com' }
  s.source           = { :path => '.' }
  s.source_files = 'supabase_crashlytics/Sources/supabase_crashlytics/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
