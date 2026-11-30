#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
readonly CHAT_DIR="build/recording-chat-validation"
readonly CHAT_BUILD_PATH="${CHAT_BUILD_PATH:-$CHAT_DIR/derived}"
readonly CHAT_MEDIA_DIR="$CHAT_DIR/media-$(uuidgen)"
mkdir -p "$CHAT_DIR"
ruby -ryaml -rjson - "$CHAT_DIR" <<'RUBY'
root=Dir.pwd
folder=ARGV[0]
spec=YAML.load_file('project.yml')
spec['name']='RecordingChatValidation'
spec['packages'].each_value{|p| p['path']=File.join(root,p['path']) if p['path']}
if ENV['STREAM_VENDOR_ROOT']
  spec['packages'].each_value{|p| p['path']=File.join(ENV['STREAM_VENDOR_ROOT'],File.basename(p['path'])) if p['path']}
end
spec['targets'].select!{|name,_| ['StreamCore','Studio'].include?(name)}
spec['targets'].each_value{|t| t['dependencies']&.reject!{|d| d['target'] && !spec['targets'].key?(d['target'])}}
spec['schemes']={}
spec['targets'].each_value do |target|
  target['sources'].map!{|s| s.is_a?(String) ? File.join(root,s) : s.merge('path'=>File.join(root,s['path']))}
  target.delete('entitlements')
end
target=spec['targets'].delete('Studio').tap{|t|t['settings']['base'].delete('PRODUCT_NAME');t['settings']['base'].delete('PRODUCT_MODULE_NAME')}
target['type']='tool'
target['settings'] ||= {}
target['settings']['base'] ||= {}
target['settings']['base']['SWIFT_ACTIVE_COMPILATION_CONDITIONS']='$(inherited) STREAM_NATIVE_VALIDATION'
target['sources'][0]={'path'=>File.join(root,'StreamMac'),'excludes'=>['StreamMacApp.swift']}
target['sources'] << File.join(root,'scripts/recording_chat_harness.swift')
target['sources'] << File.join(root,'scripts/program_recording_fixtures.swift')
spec['targets']['RecordingChatHarness']=target
spec['schemes']['RecordingChatHarness']={'build'=>{'targets'=>{'RecordingChatHarness'=>'all'}}}
require File.join(root, 'scripts/desktop_transport_fixture')
StreamDesktopTransportFixture.apply(target, root)
File.write(File.join(folder,'project.json'),JSON.pretty_generate(spec))
RUBY
xcodegen generate --spec "$CHAT_DIR/project.json" --project "$CHAT_DIR"
xcodebuild -resolvePackageDependencies -project "$CHAT_DIR/RecordingChatValidation.xcodeproj" \
  -scheme RecordingChatHarness -derivedDataPath "$CHAT_BUILD_PATH"
python3 scripts/repair_desktop_transport_archives.py "$CHAT_BUILD_PATH"
xcodebuild -project "$CHAT_DIR/RecordingChatValidation.xcodeproj" \
  -scheme RecordingChatHarness -destination 'platform=macOS' \
  -derivedDataPath "$CHAT_BUILD_PATH" CODE_SIGNING_ALLOWED=NO build
env DYLD_FRAMEWORK_PATH="${CHAT_BUILD_PATH:A}/Build/Products/Debug" \
  "${CHAT_BUILD_PATH:A}/Build/Products/Debug/RecordingChatHarness" --artifacts-dir "${CHAT_MEDIA_DIR:A}" "$@"
