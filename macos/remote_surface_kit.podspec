Pod::Spec.new do |s|
  s.name             = 'remote_surface_kit'
  s.version          = '0.1.0'
  s.summary          = 'RemoteSurface macOS presentation and direct-video plugin.'
  s.description      = 'Provides the remote_surface/texture Flutter plugin, AVSampleBufferDisplayLayer direct presenter, and App Nap session activity tracking.'
  s.homepage         = 'https://github.com/Myoland/RemoteSurface'
  s.license          = { :type => 'Proprietary' }
  s.author           = { 'Myoland' => 'engineering@myoland.example' }
  s.source           = { :path => '.' }
  s.source_files     = 'remote_surface_kit/Sources/remote_surface_kit/**/*'
  s.dependency 'FlutterMacOS'
  s.platform         = :osx, '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version    = '5.0'
end
