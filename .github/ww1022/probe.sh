#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C

case ${1-} in
    control|candidate) mode=$1 ;;
    *) echo "Usage: bash probe.sh control|candidate" >&2; exit 2 ;;
esac
[[ $# == 1 && ${GLIB_PREFIX:?} == /* ]]
[[ ${ARCHS:?} == "arm64 x86_64" || $ARCHS == "x86_64 arm64" ]]
[[ -d vd_agent.xcarchive/Products && ! -e test.pkg && ! -L test.pkg ]]
mkdir proof
work=$(mktemp -d "${TMPDIR:-/tmp}/vdagent.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'echo "Failed at line $LINENO" >&2' ERR

{
    echo "$mode $ARCHS"
    sw_vers
    uname -m
    xcodebuild -version
    xcrun --sdk macosx --show-sdk-version
    xcrun clang --version
    xcrun swiftc --version
    xcrun ld -version_details
    meson --version
    ninja --version
    pkg-config --version
    shasum -a 256 vd_agent.xcodeproj/project.pbxproj .github/workflows/build.yaml
} > proof/tools.txt 2>&1

for arch in $ARCHS; do
    for lib in gio-2.0 glib-2.0 gobject-2.0 gmodule-2.0 intl pcre2-8; do
        file="$GLIB_PREFIX/$arch/lib/lib$lib.a"
        shasum -a 256 "$file" >> proof/prefix.sha256
        slice=$(lipo -archs "$file")
        echo "$slice $file" >> proof/prefix.archs
        [[ $slice == "$arch" ]]
    done
done

function inspect() {
    local stage=$1 root=$2 program file arch out slice
    for program in spice-vdagent spice-vdagentd; do
        file="$root/usr/local/bin/$program"
        [[ -x $file ]]
        shasum -a 256 "$file" >> "proof/$stage.sha256"
        slice=$(lipo -archs "$file")
        echo "$slice $program" >> "proof/$stage.archs"
        [[ $slice == "x86_64 arm64" || $slice == "arm64 x86_64" ]]
        for arch in $ARCHS; do
            out="proof/$stage.$program.$arch"
            codesign -dv --verbose=4 --architecture "$arch" "$file" > "$out.sign" 2>&1 ||
                [[ $stage != payload ]]
            otool -arch "$arch" -L "$file" > "$out.libs"
            otool -arch "$arch" -l "$file" > "$out.loads"
            awk '
                $1 == "cmd" { cmd = $2 }
                $1 == "name" && cmd ~ /^LC_(LOAD|LOAD_WEAK|REEXPORT|LOAD_UPWARD|LAZY_LOAD)_DYLIB$/ {
                    sub(/^[[:space:]]*name[[:space:]]+/, ""); sub(/ \(offset [0-9]+\)$/, "")
                    print (cmd == "LC_LOAD_WEAK_DYLIB" ? "weak" : "required"), $0
                }
            ' "$out.loads" | sort > "$out.deps"
            grep -q '^required /usr/lib/libSystem' "$out.deps"
            if [[ $mode == control ]]; then
                grep -Fxq 'required /usr/lib/libpcre2-8.0.dylib' "$out.deps"
            elif grep -i 'libpcre2.*\.dylib' "$out.deps" "$out.libs"; then
                return 1
            fi
            if [[ $stage != build ]]; then
                diff -u "proof/build.$program.$arch.deps" "$out.deps"
            fi
        done
    done
}

inspect build vd_agent.xcarchive/Products
archive="$work/vd_agent.xcarchive"
xcodebuild archive -scheme vd_agent -archivePath "$archive" -derivedDataPath "$work/derived" \
    ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO \
    GLIB_ARM64_PREFIX="$GLIB_PREFIX/arm64" GLIB_X86_64_PREFIX="$GLIB_PREFIX/x86_64" \
    LD_GENERATE_MAP_FILE=YES LD_MAP_FILE_PATH="$work/\$(TARGET_NAME).\$(CURRENT_ARCH).map" \
    > proof/build.log 2>&1 || { tail -n 60 proof/build.log >&2; exit 1; }
shasum -a 256 -c proof/prefix.sha256 > proof/prefix.check
for program in spice-vdagent spice-vdagentd; do
    for arch in $ARCHS; do
        name="$program.$arch"
        cp "$work/$name.map" "proof/$name.map"
        grep -F "# Arch: $arch" "proof/$name.map"
        grep -F "$name.map" proof/build.log > "proof/$name.link"
        if [[ $mode == candidate ]]; then
            grep -E 'libpcre2-8\.a(\[[0-9]+\])?\(' "proof/$name.map" > "proof/$name.members"
        fi
    done
done
inspect mapped "$archive/Products"

root="$work/root"
cp -a "$archive/Products" "$root"
xattr -cr "$root"
for program in spice-vdagent spice-vdagentd; do
    codesign --force --sign - --timestamp=none --identifier "com.redhat.spice.${program#spice-}" \
        "$root/usr/local/bin/$program"
done
pkgbuild --root "$root" --identifier com.redhat.spice.vdagent --version 0.22.1 \
    --install-location / --scripts data/install_scripts "$work/Vdagent.pkg"
productbuild --package "$work/Vdagent.pkg" --identifier com.redhat.spice.vdagent \
    --version 0.22.1 "$work/test.pkg"
pkgutil --expand-full "$work/test.pkg" "$work/expanded"
component="$work/expanded/Vdagent.pkg"
cp "$work/expanded/Distribution" "$component/PackageInfo" proof/
cmp data/install_scripts/postinstall "$component/Scripts/postinstall"
for path in Library/LaunchAgents/com.redhat.spice.vdagent.plist \
            Library/LaunchDaemons/com.redhat.spice.vdagentd.plist \
            usr/local/bin/spice-vdagent usr/local/bin/spice-vdagentd; do
    cmp "$root/$path" "$component/Payload/$path"
done
for program in spice-vdagent spice-vdagentd; do
    codesign --verify --strict --all-architectures "$component/Payload/usr/local/bin/$program"
done
inspect payload "$component/Payload"
mv "$work/test.pkg" test.pkg
shasum -a 256 test.pkg > proof/package.sha256
