# Bundles the prebuilt tdjson.xcframework (macos/Frameworks/, put there by
# tools/fetch_tdlib.sh). No native code is compiled here.
Pod::Spec.new do |s|
  s.name             = 'mnemos_tdlib'
  s.version          = '0.0.1'
  s.summary          = 'TDLib (tdjson) for Mnemos.'
  s.description      = 'Prebuilt TDLib JSON interface used by Mnemos through dart:ffi.'
  s.homepage         = 'https://github.com/NotoBoto/mnemos'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = { 'Mnemos' => 'https://github.com/NotoBoto/mnemos' }
  s.source           = { :path => '.' }
  s.dependency 'FlutterMacOS'
  s.platform = :osx, '12.0'
  s.vendored_frameworks = 'Frameworks/tdjson.xcframework'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
