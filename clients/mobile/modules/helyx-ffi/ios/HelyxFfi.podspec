# The Expo module over the UniFFI bindings of clients/rust/ffi. The generated
# Swift file and the XCFramework of the Rust library come from
# scripts/build-rust.sh into Generated/ (never committed).
Pod::Spec.new do |s|
  s.name           = 'HelyxFfi'
  s.version        = '0.1.0'
  s.summary        = 'The Helyx client kit for the Helyx Code companion app'
  s.description    = 'An Expo module that bridges the UniFFI Connection of clients/rust/ffi to JS.'
  s.author         = 'Helyx'
  s.homepage       = 'https://github.com/helyx'
  s.license        = { :type => 'Proprietary' }
  s.platforms      = { :ios => '15.1' }
  s.source         = { :git => '' }
  s.static_framework = true
  s.swift_version  = '5.9'

  s.dependency 'ExpoModulesCore'

  s.source_files = '*.swift', 'Generated/*.swift'
  s.vendored_frameworks = 'Generated/HelyxClientFfi.xcframework'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_COMPILATION_MODE' => 'wholemodule'
  }
end
