#!/bin/bash
# Build an unsigned device IPA for signing and installation with Sideloadly.
# Compatible with the Bash 3.2 included in macOS; no third-party build tools.
set -euo pipefail

fail() {
    printf '\nОшибка: %s\n' "$*" >&2
    exit 1
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    printf 'Использование: bash build_ipa.sh [папка ios с FckCensor.xcodeproj]\n'
    printf 'Результат: dist/FckCensor-unsigned.ipa внутри указанной папки.\n'
    exit 0
fi

[[ "$#" -le 1 ]] || fail 'Укажи только одну папку проекта или запусти без аргументов.'
[[ "$(uname -s)" == "Darwin" ]] || fail 'Сборка выполняется на Mac с Xcode. Готовый IPA можно установить с Windows.'

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
project_dir="${1:-$script_dir}"
[[ -d "$project_dir" ]] || fail "Папка не найдена: $project_dir"
project_dir="$(cd "$project_dir" && pwd -P)"
[[ -f "$project_dir/FckCensor.xcodeproj/project.pbxproj" ]] || fail 'В выбранной папке нет FckCensor.xcodeproj. Передай путь к папке ios.'

# Prefer the normal Xcode installation without changing the system xcode-select setting.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
/usr/bin/xcrun --find xcodebuild >/dev/null 2>&1 || fail 'Открой установленный Xcode и заверши первоначальную настройку компонентов.'
/usr/bin/xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 || fail 'В Xcode отсутствует поддержка iOS. Открой настройки Xcode и установи платформу iOS.'

output_dir="$project_dir/dist"
mkdir -p "$output_dir"
log_path="$output_dir/build-iphone.log"
temp_root="${TMPDIR:-/tmp}"
temp_root="${temp_root%/}"
work_dir="$(mktemp -d "$temp_root/fckcensor-ipa.XXXXXX")"
cleanup() {
    # Only remove the unique temporary directory made by this invocation.
    if [[ -n "$work_dir" && "$work_dir" == "$temp_root"/fckcensor-ipa.* && -d "$work_dir" ]]; then
        /bin/rm -rf -- "$work_dir"
    fi
}
trap cleanup EXIT

printf 'Проверяем очередь, синхронизацию, аудио и текст песен…\n'
if ! /usr/bin/xcrun swift test --package-path "$project_dir/Core" \
    --scratch-path "$work_dir/core-tests" 2>&1 | /usr/bin/tee "$output_dir/core-tests.log"; then
    fail "Проверки не прошли. Подробности сохранены в $output_dir/core-tests.log"
fi

printf 'Проверяем запуск и обновления карточки волны…\n'
if ! /usr/bin/xcrun swift test --package-path "$project_dir" \
    --scratch-path "$work_dir/visual-tests" 2>&1 | /usr/bin/tee "$output_dir/visual-tests.log"; then
    fail "Проверки карточки не прошли. Подробности сохранены в $output_dir/visual-tests.log"
fi

printf 'Собираем F_ckCensor для iPhone. Телефон можно оставить отключённым.\n'
if ! /usr/bin/xcrun xcodebuild \
    -quiet \
    -project "$project_dir/FckCensor.xcodeproj" \
    -scheme FckCensor \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$work_dir/build" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= \
    DEVELOPMENT_TEAM= \
    build 2>&1 | /usr/bin/tee "$log_path"; then
    fail "Сборка не завершилась. Подробности сохранены в $log_path"
fi

app_path="$work_dir/build/Build/Products/Release-iphoneos/FckCensor.app"
[[ -d "$app_path" ]] || fail 'Xcode не создал приложение для iPhone.'
platform="$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformName' "$app_path/Info.plist")"
[[ "$platform" == "iphoneos" ]] || fail 'Получилась сборка для другой платформы, упаковка отменена.'
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app_path/Info.plist")"
architectures="$(/usr/bin/xcrun lipo -archs "$app_path/$executable")"
[[ " $architectures " == *" arm64 "* ]] || fail 'В приложении нет сборки arm64 для iPhone.'

mkdir -p "$work_dir/Payload"
/usr/bin/ditto "$app_path" "$work_dir/Payload/FckCensor.app"
/usr/bin/ditto -c -k --keepParent "$work_dir/Payload" "$work_dir/FckCensor-unsigned.ipa"
/usr/bin/unzip -tq "$work_dir/FckCensor-unsigned.ipa" >/dev/null
/bin/mv -f "$work_dir/FckCensor-unsigned.ipa" "$output_dir/FckCensor-unsigned.ipa"

printf '\nГотово: %s\n' "$output_dir/FckCensor-unsigned.ipa"
printf 'Открой этот IPA в Sideloadly на Mac или Windows для подписи своим Apple ID и установки.\n'
printf 'Сайт: https://sideloadly.io/\n'
printf 'При бесплатном Apple ID подпись нужно продлевать каждые 7 дней.\n'
