#!/bin/bash
set -uo pipefail
platform=$1
T=$RUNNER_TEMP
phase() { local n=$1; shift; local s=$SECONDS; "$@"; local c=$?; echo "PHASE $n $((SECONDS - s))s exit $c"; }
if [[ $platform == ios ]]; then scheme=MumlaiOS destination=generic/platform=iOS changed=ios/MumlaiOS/Sources/UI/ContentView.swift extra=()
else scheme=MumlaMac destination=generic/platform=macOS changed=Mumla/Onboarding.swift extra=(PRODUCT_BUNDLE_IDENTIFIER=emileberhard.WisprClone ENABLE_APP_SANDBOX=NO); fi
[[ -f $changed ]] || changed=$(git ls-files "$(dirname "$changed" | cut -d/ -f1-2)/*.swift" | head -1)
echo "one-file change: $changed"
sysctl -n hw.ncpu hw.memsize
phase resolve xcodebuild -resolvePackageDependencies -project Mumla.xcodeproj -scheme $scheme -clonedSourcePackagesDirPath "$T/SourcePackages" -onlyUsePackageVersionsFromResolvedFile
git diff
archive() {
  local name=$1 version=$2; shift 2
  rm -rf "$T/dd" "$T/a.xcarchive"
  phase "$name" xcodebuild archive -showBuildTimingSummary -project Mumla.xcodeproj -scheme $scheme -configuration Release \
    -destination $destination -derivedDataPath "$T/dd" -clonedSourcePackagesDirPath "$T/SourcePackages" -archivePath "$T/a.xcarchive" \
    -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates "${extra[@]}" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="${version//./}" CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO "$@" > "$T/$name.log" 2>&1
  grep '^PHASE' "$T/$name.log" || true
  sed -n '/Build Timing Summary/,$p' "$T/$name.log" | grep -v '^$' | head -30
  grep -E 'error:' "$T/$name.log" | head -20
  grep -iE 'cacheable tasks|cache hit' "$T/$name.log" | tail -3
}
cache=(COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$T/cas" COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES)
s=$SECONDS; archive cold 0.0.1 "${cache[@]}"; echo "PHASE cold-archive $((SECONDS - s))s"
du -sh "$T/cas"; s=$SECONDS; tar -C "$T" -cf - cas | zstd -T0 -3 -q -o "$T/cas.tzst"; ls -lh "$T/cas.tzst"; echo "PHASE cas-pack $((SECONDS - s))s"
s=$SECONDS; archive warm 0.0.2 "${cache[@]}"; echo "PHASE warm-archive $((SECONDS - s))s"
printf '\nprivate let measuredChange = 41\n' >> "$changed"
s=$SECONDS; archive onefile 0.0.3 "${cache[@]}"; echo "PHASE onefile-archive $((SECONDS - s))s"
