Pod::Spec.new do |s|
  s.name             = 'remote_surface_kit'
  s.version          = '0.1.0'
  s.summary          = 'RemoteSurface presentation plugin for macOS and iOS.'
  s.description      = 'Provides the remote_surface/texture Flutter plugin: Flutter textures on both platforms, and on macOS the AVSampleBufferDisplayLayer direct presenter and App Nap session activity tracking.'
  s.homepage         = 'https://github.com/Myoland/RemoteSurface'
  s.license          = { :type => 'Proprietary' }
  s.author           = { 'Myoland' => 'engineering@myoland.example' }
  s.source           = { :path => '.' }
  s.source_files     = 'remote_surface_kit/Sources/remote_surface_kit/**/*'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  # The plugin itself only needs these. The bridge it loads at run time
  # (native/build-ios.sh) needs iOS 18, and so does an app that embeds it.
  s.ios.deployment_target = '13.0'
  s.osx.deployment_target = '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version    = '5.0'
end
