#!/usr/bin/env bash
# Upstream nightly 50416197451, rustdesk/rustdesk@e52d5a3c (unchanged flutter_ffi.rs).
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-ios}" in
  ios|simulator|widgets)
    artifact=17279522051
    digest=6bcd613aa2c704aebac29c0df38eb753fa49fec944c00d4aa5b419187ff044e3
    ;;
  mac)
    artifact=17280485225
    digest=b06c6d231bfe76c37a58cb8302c08869d02571d06eec1a85bf21f7d444caa22b
    ;;
  *) exit 2 ;;
esac
mkdir -p build/ipad-audio
file="build/ipad-audio/bridge-$artifact.zip"
if [[ ! -f "$file" ]]; then
  gh api "repos/rustdesk/rustdesk/actions/artifacts/$artifact/zip" > "$file.part"
  echo "$digest  $file.part" | shasum -a 256 -c -
  mv "$file.part" "$file"
fi
echo "$digest  $file" | shasum -a 256 -c -
unzip -qo "$file"
