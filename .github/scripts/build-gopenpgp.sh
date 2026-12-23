#!/bin/bash
# Build upstream's six mobile packages plus KyPost's boundary in ONE Go runtime.
# No release/tag is created. The source pin and Go checksum database verify inputs.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SOURCE="$ROOT/Dependencies/KyPostCrypto"
OUTPUT="$ROOT/Dependencies/GopenPGP/gopenpgp.xcframework"
WORK="$ROOT/Dependencies/.build/gopenpgp"
source "$ROOT/Dependencies/gopenpgp.env"
cd "$SOURCE"
PIN=$(go list -m -f '{{.Version}}' github.com/ProtonMail/gopenpgp/v3)
[ "$PIN" = "$GOPENPGP_VERSION" ] || { echo 'Go module and gopenpgp.env pins differ' >&2; exit 1; }
KEY=$({ cat "$ROOT/.github/scripts/build-gopenpgp.sh" "$ROOT/Dependencies/gopenpgp.env" go.mod go.sum pqc.go; go version; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1)
if [ -f "$OUTPUT/.source-key" ] && [ "$(cat "$OUTPUT/.source-key")" = "$KEY" ]; then exit 0; fi
UPSTREAM=$(go mod download -json "github.com/ProtonMail/gopenpgp/v3@$PIN" | python3 -c 'import json,sys; print(json.load(sys.stdin)["Dir"])')
rm -rf "$WORK"
mkdir -p "$WORK"
cp -R "$UPSTREAM/." "$WORK/"
chmod -R u+w "$WORK"
mkdir "$WORK/pqc"
cp pqc.go "$WORK/pqc/"
GOMOBILE_SOURCE=$(go mod download -json "golang.org/x/mobile@$GOMOBILE_VERSION" | python3 -c 'import json,sys; print(json.load(sys.stdin)["Dir"])')
cp -R "$GOMOBILE_SOURCE" "$WORK/gomobile-src"
chmod -R u+w "$WORK/gomobile-src"
cd "$WORK"
go mod edit -go=1.26.6
go mod tidy
# Retain upstream's package list, tags and gomobile invocation. Fail on drift.
GOMOBILE_VERSION="$GOMOBILE_VERSION" python3 - <<'PY'
from pathlib import Path
import os
p = Path('build.sh')
s = p.read_text()
old = '-ldflags="-s -w "'
assert s.count(old) == 1, 'upstream linker flags changed'
s = s.replace(old, '-ldflags="-s -w -X=runtime.godebugDefault=asyncpreemptoff=1"')
anchor = 'import github.com/ProtonMail/gopenpgp/v3/profile'
assert s.count(anchor) == 1, 'upstream package list changed'
s = s.replace(anchor, anchor + '\nimport github.com/ProtonMail/gopenpgp/v3/pqc')
assert s.count('@latest') == 2, 'upstream gomobile installs changed'
s = s.replace('@latest', '@' + os.environ['GOMOBILE_VERSION'])
# gomobile asks `go list -m -json all` for each architecture, all at once. That needs the network
# when the module cache is cold, and gomobile drops its error and writes an empty go.mod, which
# fails later as "missing module declaration". So: ask once before it starts, build one
# architecture at a time, and let the pinned gomobile report the error.
build = 'go build golang.org/x/mobile/cmd/gomobile\n'
assert s.count(build) == 1, 'upstream gomobile build changed'
s = s.replace(build, 'go build -C gomobile-src -o ../gomobile ./cmd/gomobile\n')
bind = './gomobile bind '
assert s.count(bind) == 1, 'upstream gomobile call changed'
s = s.replace(bind, 'go list -m -json all >/dev/null\n\t' + bind)
p.write_text(s)
p = Path('gomobile-src/cmd/gomobile/bind.go')
s = p.read_text()
old = '\t\t// Module information is not available at src.\n\t\treturn nil, nil\n'
assert s.count(old) == 1, 'gomobile error handling changed'
s = s.replace(old, '\t\treturn nil, fmt.Errorf("%s: %w\\n%s", cmd, err, stderr.String())\n')
old = '\toutput, err := cmd.Output()\n'
assert s.count(old) == 1, 'gomobile module query changed'
s = s.replace(old, '\tvar stderr bytes.Buffer\n\tcmd.Stderr = &stderr\n' + old)
p.write_text(s)
p = Path('gomobile-src/cmd/gomobile/bind_iosapp.go')
s = p.read_text()
for group in ('gobindWG', 'buildWG'):
    old = f'\tvar {group} errgroup.Group\n'
    assert s.count(old) == 1, 'gomobile parallel steps changed'
    s = s.replace(old, old + f'\t{group}.SetLimit(1)\n')
p.write_text(s)
PY
bash build.sh apple
SLICES=0
while IFS= read -r BIN; do
 ARCHS=$(lipo -archs "$BIN" | wc -w | tr -d ' ')
 HITS=$(strings -a "$BIN" | grep -c '^asyncpreemptoff=1$' || true)
 [ "$HITS" = "$ARCHS" ] || { echo "Missing runtime default: $BIN" >&2; exit 1; }
 SLICES=$((SLICES + 1))
done < <(find dist/apple/gopenpgp.xcframework -type f -name Gopenpgp)
[ "$SLICES" = 3 ]
rm -rf "$OUTPUT"
cp -R dist/apple/gopenpgp.xcframework "$OUTPUT"
printf '%s\n' "$KEY" > "$OUTPUT/.source-key"
