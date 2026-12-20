#!/bin/bash
# Called by the MatineeiOS "Embed Python" phase for both simulator and physical device builds.
set -euo pipefail

RUNTIME="$PROJECT_DIR/iOSRuntime"
if [ ! -d "$RUNTIME/Python.xcframework" ] || [ ! -d "$RUNTIME/app_packages" ]; then
    echo "error: run Scripts/fetch_runtime_ios.sh first" >&2
    exit 1
fi

# BeeWare re-signs each extension after converting it to a framework. An unsigned build
# has no Xcode identity, so use ad hoc signatures for the nested frameworks only.
if [ "${CODE_SIGNING_ALLOWED:-YES}" = NO ]; then
    EXPANDED_CODE_SIGN_IDENTITY=-
    EXPANDED_CODE_SIGN_IDENTITY_NAME="Ad Hoc"
fi
source "$RUNTIME/Python.xcframework/build/utils.sh"
case "$PLATFORM_NAME" in
    iphoneos) SLICE=ios-arm64 ;;
    iphonesimulator) SLICE=ios-arm64_x86_64-simulator ;;
    *) echo "error: unsupported Python platform $PLATFORM_NAME" >&2; exit 1 ;;
esac
APP="$CODESIGNING_FOLDER_PATH"
mkdir -p "$APP/Frameworks"
rsync -a --delete --exclude Headers "$RUNTIME/Python.xcframework/$SLICE/Python.framework" "$APP/Frameworks/"
/usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" ${OTHER_CODE_SIGN_FLAGS:-} -o runtime \
    --timestamp=none "$APP/Frameworks/Python.framework"
install_python iOSRuntime/Python.xcframework
rsync -a --delete "$RUNTIME/app_packages/" "$APP/python/lib/python3.13/site-packages/"
# These workers are declared build phase outputs. Xcode must sign the app again
# after install_python re-signs the embedded frameworks, even on a repeat build.
mkdir -p "$APP/worker"
cp "$PROJECT_DIR/Worker/matinee_worker.py" "$PROJECT_DIR/Worker/ios_worker.py" "$APP/worker/"
if [ "$CONFIGURATION" = Debug ]; then
    cp "$PROJECT_DIR/Matinee/ModelSelfTest.json" "$APP/"
fi
