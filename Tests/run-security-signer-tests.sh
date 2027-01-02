#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/security-signer-tests.XXXXXX")"
fixtures="$test_root/fixtures"
mkdir -p "$fixtures/Guest.app/PlugIns/Helper.appex" "$fixtures/Guest.app/Frameworks" "$fixtures/Empty.app"

# Use the same exact SwiftASN1 revision as the app's checked-in resolution.
revision="$(python3 - "$repo_root" <<'PY'
import json, pathlib, sys
resolved = pathlib.Path(sys.argv[1]) / 'LiveContainer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
pins = json.loads(resolved.read_text())['pins']
print(next(pin['state']['revision'] for pin in pins if pin['identity'] == 'swift-asn1'))
PY
)"
git init -q "$test_root/swift-asn1"
git -C "$test_root/swift-asn1" fetch -q --depth=1 https://github.com/apple/swift-asn1.git "$revision"
git -C "$test_root/swift-asn1" checkout -q --detach FETCH_HEAD
test "$(git -C "$test_root/swift-asn1" rev-parse HEAD)" = "$revision"
asn1_sources=()
while IFS= read -r -d '' source; do asn1_sources+=("$source"); done < <(find "$test_root/swift-asn1/Sources/SwiftASN1" -name '*.swift' -print0)
xcrun swiftc -swift-version 5 -parse-as-library -emit-library -emit-module -module-name SwiftASN1 \
    -emit-module-path "$test_root/SwiftASN1.swiftmodule" -o "$test_root/libSwiftASN1.dylib" "${asn1_sources[@]}"
xcrun swiftc -swift-version 5 -parse-as-library -emit-library -emit-module -module-name SignerParser \
    -emit-module-path "$test_root/SignerParser.swiftmodule" -emit-objc-header-path "$test_root/LiveContainerSwiftUI-Swift.h" \
    -I "$test_root" -L "$test_root" -lSwiftASN1 -Xlinker -rpath -Xlinker "$test_root" \
    "$repo_root/LiveContainerSwiftUI/codesign/PKCS12Parser.swift" \
    "$repo_root/LiveContainerSwiftUI/codesign/PKCS12Crypto.swift" -o "$test_root/libSignerParser.dylib"

# A standalone Swift library omits internal classes from its generated header.
# The production parser still registers this @objc class and selector. Resolve
# it through the runtime so this harness uses the unchanged implementation.
cat > "$test_root/LiveContainerSwiftUI-Swift.h" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Security/Security.h>
@protocol LCPKCS12ParserTestBridge
+ (SecIdentityRef _Nullable)identityWithData:(NSData * _Nonnull)data password:(NSString * _Nonnull)password error:(NSError * _Nullable * _Nullable)error;
@end
#define LCPKCS12Parser ((Class<LCPKCS12ParserTestBridge>)NSClassFromString(@"LCPKCS12Parser"))
OBJC

openssl_bin="$(brew --prefix openssl@3)/bin/openssl"
"$openssl_bin" req -x509 -newkey rsa:2048 -nodes -keyout "$fixtures/rsa.key" -out "$fixtures/rsa.pem" \
    -days 2 -subj /CN=LiveContainer-Signer-Test/OU=TESTTEAM42 \
    -addext extendedKeyUsage=codeSigning -addext keyUsage=digitalSignature >/dev/null 2>&1
"$openssl_bin" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$fixtures/ec.key" -out "$fixtures/ec.pem" -days 2 \
    -subj /CN=LiveContainer-EC-Test/OU=TESTTEAM42 \
    -addext extendedKeyUsage=codeSigning -addext keyUsage=digitalSignature >/dev/null 2>&1
for kind in rsa ec; do
    "$openssl_bin" x509 -in "$fixtures/$kind.pem" -outform DER -out "$fixtures/$kind.der"
    "$openssl_bin" pkcs12 -export -inkey "$fixtures/$kind.key" -in "$fixtures/$kind.pem" \
        -out "$fixtures/$kind-modern.p12" -passout pass:test-password -iter 2048
done
"$openssl_bin" pkcs12 -export -inkey "$fixtures/rsa.key" -in "$fixtures/rsa.pem" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
    -out "$fixtures/rsa-legacy.p12" -passout pass:test-password -iter 2048
"$openssl_bin" pkcs12 -export -legacy -inkey "$fixtures/rsa.key" -in "$fixtures/rsa.pem" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-RC2-40 -macalg sha1 \
    -out "$fixtures/rsa-rc2.p12" -passout pass:test-password -iter 2048
"$openssl_bin" pkcs12 -export -inkey "$fixtures/rsa.key" -in "$fixtures/rsa.pem" \
    -out "$fixtures/rsa-unicode.p12" -passout 'pass:密碼🔐' -iter 2048
"$openssl_bin" pkcs12 -export -inkey "$fixtures/rsa.key" -in "$fixtures/rsa.pem" \
    -out "$fixtures/rsa-empty.p12" -passout pass: -iter 2048
"$openssl_bin" pkcs12 -export -nokeys -in "$fixtures/rsa.pem" \
    -out "$fixtures/certificate-only.p12" -passout pass:test-password -iter 2048

cat > "$test_root/fixture.c" <<'C'
int main(void) { return 0; }
C
xcrun clang -arch arm64 "$test_root/fixture.c" -o "$fixtures/Guest.app/Guest"
cp "$fixtures/Guest.app/Guest" "$fixtures/Guest.app/PlugIns/Helper.appex/Helper"
xcrun clang -arch arm64 -dynamiclib "$test_root/fixture.c" -o "$fixtures/Guest.app/Frameworks/Tweak.dylib"
python3 - "$fixtures" "$test_root" <<'PY'
import pathlib, plistlib, struct, sys
fixtures, root = map(pathlib.Path, sys.argv[1:])
# Metal archives also have MH_MAGIC_64, but must not be signed as CPU executables.
(fixtures/'Guest.app/default.metallib').write_bytes(struct.pack('<8I', 0xfeedfacf, 0x01000013, 0, 0, 0, 0, 0, 0))
# Java .class files share the 0xCAFEBABE magic with FAT_CIGAM, but must not be treated as Mach-O.
(fixtures/'Guest.app/Sample.class').write_bytes(struct.pack('>IHH', 0xcafebabe, 0, 52) + b'\x00' * 16)
app = root/'SignerTests.app/Contents'
(app/'MacOS').mkdir(parents=True)
(app/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.livecontainer.tests.signer', 'CFBundleExecutable':'SignerTests', 'CFBundlePackageType':'APPL'}))
PY
xcrun clang -fobjc-arc -fmodules -Wall -Wextra -Wno-unused-parameter \
    -I "$test_root" -I "$repo_root/LiveContainer" -framework Foundation -framework Security \
    "$repo_root/Tests/SecuritySignerTests.m" -L "$test_root" -lSignerParser -lSwiftASN1 \
    -Wl,-rpath,"$test_root" -o "$test_root/SignerTests.app/Contents/MacOS/SignerTests"
"$test_root/SignerTests.app/Contents/MacOS/SignerTests" "$fixtures"
