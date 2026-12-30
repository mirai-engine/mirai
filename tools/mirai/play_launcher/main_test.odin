package play_launcher

import "core:testing"

@(test)
play_package_root_resolves_flat_and_macos_bundle_paths :: proc(t:^testing.T) {
    testing.expect_value(t,play_package_root("/opt/mirai-play"),"/opt/mirai-play")
    testing.expect_value(t,play_package_root("/opt/mirai-play/Mirai Play.app/Contents/MacOS"),"/opt/mirai-play")
    testing.expect_value(t,play_package_root("/tmp/MacOS"),"/tmp/MacOS")
}
