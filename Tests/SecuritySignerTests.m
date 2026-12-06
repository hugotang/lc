#import "../LiveContainerSwiftUI/codesign/CodeSigner.m"
#include <assert.h>
#include <sys/stat.h>

static NSURL *fixtures;

static NSURL *fixture(NSString *name) {
    return [fixtures URLByAppendingPathComponent:name];
}

static NSData *fixtureData(NSString *name) {
    NSData *data = [NSData dataWithContentsOfURL:fixture(name)];
    assert(data.length);
    return data;
}

static void checkIdentity(NSString *name, NSString *password, NSString *certificateName) {
    NSError *error = nil;
    SecIdentityRef identity = copyPKCS12Identity(fixtureData(name), password, &error);
    assert(identity && !error);
    SecCertificateRef certificate = NULL;
    assert(SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess);
    NSData *actual = CFBridgingRelease(SecCertificateCopyData(certificate));
    assert([actual isEqual:fixtureData(certificateName)]);
    SecKeyRef key = NULL;
    assert(SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess);
    NSData *message = [@"PKCS12 identity regression" dataUsingEncoding:NSUTF8StringEncoding];
    SecKeyAlgorithm algorithm = [name hasPrefix:@"ec-"]
        ? kSecKeyAlgorithmECDSASignatureMessageX962SHA256 : kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256;
    CFErrorRef keyError = NULL;
    CFDataRef signature = SecKeyCreateSignature(key, algorithm, (__bridge CFDataRef)message, &keyError);
    assert(signature && !keyError);
    SecKeyRef publicKey = SecCertificateCopyKey(certificate);
    assert(SecKeyVerifySignature(publicKey, algorithm, (__bridge CFDataRef)message, signature, &keyError));
    assert(!keyError);
    CFRelease(publicKey);
    CFRelease(signature);
    CFRelease(key);
    CFRelease(certificate);
    CFRelease(identity);

    LCCertWrapper *wrapper = [LCCertWrapper certificateWithPKCS12Data:fixtureData(name) password:password error:&error];
    assert(wrapper && !error);
    assert([wrapper.organizationalUnit isEqual:@"TESTTEAM42"]);
    assert([wrapper.notValidAfter timeIntervalSinceNow] > 0);
}

static void testCertificateImports(void) {
    checkIdentity(@"rsa-modern.p12", @"test-password", @"rsa.der");
    checkIdentity(@"rsa-legacy.p12", @"test-password", @"rsa.der");
    checkIdentity(@"rsa-rc2.p12", @"test-password", @"rsa.der");
    checkIdentity(@"rsa-unicode.p12", @"密碼🔐", @"rsa.der");
    checkIdentity(@"rsa-empty.p12", @"", @"rsa.der");
    checkIdentity(@"rsa-empty.p12", @"store-supplied-password", @"rsa.der");
    checkIdentity(@"ec-modern.p12", @"test-password", @"ec.der");
    for (NSData *invalid in @[NSData.data, [@"invalid" dataUsingEncoding:NSUTF8StringEncoding],
                              fixtureData(@"rsa-modern.p12"), fixtureData(@"certificate-only.p12")]) {
        NSError *error = nil;
        SecIdentityRef identity = copyPKCS12Identity(invalid, @"wrong-password", &error);
        assert(!identity && error);
    }
    NSError *error = nil;
    assert(!copyPKCS12Identity(fixtureData(@"certificate-only.p12"), @"test-password", &error) && error);
}

static void checkSignature(NSURL *url) {
    SecStaticCodeRef code = NULL;
    assert(SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) == errSecSuccess);
    CFErrorRef validationError = NULL;
    OSStatus status = SecStaticCodeCheckValidityWithErrors(code, kSecCSCheckAllArchitectures, NULL, &validationError);
    NSError *error = CFBridgingRelease(validationError);
    if (status != errSecSuccess) NSLog(@"Signature verification failed for %@: %d %@", url.path, (int)status, error);
    assert(status == errSecSuccess);
    CFRelease(code);
}

static void waitForSigning(NSURL *bundle, NSArray<NSURL *> *files, NSData *key, BOOL expectedSuccess) {
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block NSUInteger callbacks = 0;
    void (^completion)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
        NSLog(@"Signing %@: expected=%d actual=%d error=%@", bundle ?: files, expectedSuccess, success, error);
        assert(success == expectedSuccess);
        assert(success ? error == nil : error != nil);
        callbacks++;
        dispatch_semaphore_signal(finished);
    };
    NSProgress *progress = bundle
        ? [SecuritySigner signWithAppURL:bundle key:key pass:@"test-password" completionHandler:completion]
        : [SecuritySigner signWithFileURLs:files key:key pass:@"test-password" completionHandler:completion];
    assert(progress);
    assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0);
    assert(callbacks == 1);
    if (expectedSuccess) assert(progress.completedUnitCount == progress.totalUnitCount);
}

static void testSigning(void) {
    NSURL *bundle = fixture(@"Guest.app");
    NSURL *main = [bundle URLByAppendingPathComponent:@"Guest"];
    NSURL *helper = [bundle URLByAppendingPathComponent:@"PlugIns/Helper.appex/Helper"];
    NSURL *library = [bundle URLByAppendingPathComponent:@"Frameworks/Tweak.dylib"];
    NSURL *metal = [bundle URLByAppendingPathComponent:@"default.metallib"];
    NSData *metalBefore = [NSData dataWithContentsOfURL:metal];
    NSError *error = nil;
    NSArray<NSURL *> *files = nestedMachOFiles(bundle, &error);
    assert(!error && files.count == 3);
    assert([files.firstObject.lastPathComponent isEqual:@"Helper"]);
    assert(!isMachOExecutable(metal));

    struct stat before, after;
    assert(stat(main.fileSystemRepresentation, &before) == 0);
    waitForSigning(bundle, nil, fixtureData(@"rsa-modern.p12"), YES);
    assert(stat(main.fileSystemRepresentation, &after) == 0 && before.st_ino != after.st_ino);
    for (NSURL *file in files) checkSignature(file);
    assert([metalBefore isEqual:[NSData dataWithContentsOfURL:metal]]);

    // Standalone tweak signing also uses a fresh inode.
    waitForSigning(nil, @[library], fixtureData(@"rsa-legacy.p12"), YES);
    checkSignature(library);
    NSData *mainBefore = [NSData dataWithContentsOfURL:main];
    waitForSigning(nil, @[main], [@"bad identity" dataUsingEncoding:NSUTF8StringEncoding], NO);
    assert([mainBefore isEqual:[NSData dataWithContentsOfURL:main]]);

    // A missing file must fail the whole request without creating that file.
    // Security.framework can sign non-Mach-O data on macOS, so a text file is
    // not a portable failure fixture for this API.
    NSURL *missing = fixture(@"missing.dylib");
    waitForSigning(nil, @[library, missing], fixtureData(@"rsa-modern.p12"), NO);
    checkSignature(library);
    assert(![NSFileManager.defaultManager fileExistsAtPath:missing.path]);
    waitForSigning(fixture(@"Empty.app"), nil, fixtureData(@"rsa-modern.p12"), NO);

    NSData *entitlements = [NSPropertyListSerialization dataWithPropertyList:@{@"com.livecontainer.test": @YES}
        format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    assert(entitlements && !error);
    assert([SecuritySigner adhocSignMachOAtPath:helper bundleId:@"com.livecontainer.test.helper" entitlementData:entitlements]);
    checkSignature(helper);
    assert(![SecuritySigner adhocSignMachOAtPath:missing bundleId:@"missing" entitlementData:entitlements]);
    assert(![NSFileManager.defaultManager fileExistsAtPath:missing.path]);
    for (NSURL *url in [NSFileManager.defaultManager enumeratorAtURL:fixtures includingPropertiesForKeys:nil options:0 errorHandler:nil]) {
        assert(![url.lastPathComponent hasPrefix:@".lc-sign-"]);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2 && NSBundle.mainBundle.bundleIdentifier.length);
        assert(NSClassFromString(@"LCPKCS12Parser"));
        fixtures = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        testCertificateImports();
        testSigning();
    }
    puts("Security signer tests passed (RSA/EC PKCS12, legacy/modern/empty passwords, nested helpers, tweaks, atomic replacement and failure propagation)");
    return 0;
}
