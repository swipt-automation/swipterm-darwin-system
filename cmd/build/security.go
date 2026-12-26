package main

import (
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/sagernet/sing/common"
)

var security = []pkg{
	{
		name:   "libsecurity",
		source: securitySource,
		grafts: slices.Concat(
			[]graft{
				{caSource, filepath.Base(caSource.url), "cert.pem"},
				{xnuSource, "EXTERNAL_HEADERS/CoreEntitlements", "include/CoreEntitlements"},
				{securitySource, "trust/headers/SecAppleCorporateAnchors.h", "include/Security/SecAppleCorporateAnchors.h"},
				{securitySource, "OSX/libsecurity_codesigning/lib/SecRequirementPrivLWCR.h", "include/Security/SecRequirementPrivLWCR.h"},
				{securitySource, "OSX/libsecurity_codesigning/lib/SecCodeSignerRemote.h", "include/Security/SecCodeSignerRemote.h"},
				{securitySource, "OSX/sec/Security/SecTrustStatusCodes.h", "include/Security/SecTrustStatusCodes.h"},
				{securitySource, "OSX/include/security_keychain/TrustSettingsSchema.h", "include/Security/TrustSettingsSchema.h"},
			},
			// The sources of iOS's library, which use SecKey instead of CSSM.
			securityFiles("libsecurity_smime/lib", "OSX/libsecurity_smime/lib", "cmscipher.c", "cmspubkey.c", "crypto-embedded.c"),
			securityFiles("header_symlinks/Security", "include/Security",
				"SecCmsBase.h", "SecCmsContentInfo.h", "SecCmsDecoder.h", "SecCmsDigestContext.h", "SecCmsDigestedData.h",
				"SecCmsEncoder.h", "SecCmsEncryptedData.h", "SecCmsEnvelopedData.h", "SecCmsMessage.h", "SecCmsRecipientInfo.h",
				"SecCmsSignedData.h", "SecCmsSignerInfo.h", "SecSMIME.h"),
			securityFiles("OSX/libsecurity_smime/lib", "include/Security", "tsaSupport.h", "tsaTemplates.h"),
			securityFiles("OSX/include/security_asn1", "include/Security",
				"SecAsn1Types.h", "SecAsn1Templates.h", "SecAsn1Coder.h", "secasn1t.h", "keyTemplates.h", "X509Templates.h", "nameTemplates.h"),
		),
		build: steps(
			in("codesigning", compileCodeSigning),
			in("smime", compileMessageSyntax),
			func(b *builder, directory string, root string) error {
				objects, err := filepath.Glob(filepath.Join(directory, "*/*.o"))
				if err != nil {
					return err
				}
				return wrapper{
					installName: publicFrameworks + "Security.framework/Versions/A/Security",
					links:       []string{"libc++", "libbsm", "libsqlite3", "libCoreEntitlements", "Foundation", "CoreFoundation"},
					cflags: []string{
						"-Wno-deprecated-declarations", "-isystem", b.headers, "-isystem", filepath.Join(b.deps, "include"),
						"-DSECURITY_ANCHORS=" + strconv.Quote(filepath.Join(directory, "cert.pem")),
					},
					ldflags: append(objects, "-Wl,-load_hidden,"+filepath.Join(b.deps, "lib/libcrypto.a"), "-Wl,-dead_strip"),
				}.build(b, directory, root)
			},
			in("SecurityTool/macOS", buildSecurityTool),
		),
		ship: []string{"System/Library/Frameworks/Security.framework/Versions/A/Security", "usr/bin/security"},
	},
	{
		name:   "codesign",
		grafts: []graft{{xnuSource, "EXTERNAL_HEADERS", "include"}},
		build: func(b *builder, directory string, root string) error {
			flags := slices.Concat(ownSource, []string{
				"-fobjc-arc", "-idirafter", "include", "-iquote", ".",
				"-framework", "CoreFoundation", "-framework", "Foundation", "-framework", "Security", "-lCoreEntitlements",
			})
			return steps(
				compile("usr/bin/codesign", append(slices.Clone(flags),
					"main.m", "display.m", "identity.m", "tool.m", "verify.m", "-Wno-deprecated-declarations")...),
				compile("usr/bin/derq", append(flags, "derq/main.m", "tool.m")...),
			)(b, directory, root)
		},
		ship: []string{"usr/bin/codesign", "usr/bin/derq"},
	},
}

func securityFiles(directory string, target string, names ...string) []graft {
	return common.Map(names, func(name string) graft {
		return graft{securitySource, directory + "/" + name, target + "/" + name}
	})
}

func sourceFiles(directory string, names string, extension string) []string {
	return common.Map(strings.Fields(names), func(name string) string { return directory + "/" + name + extension })
}

func compileObjects(flags []string, sources ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return b.command(directory, nil, b.cc, slices.Concat(b.cflags, []string{"-c", "-DNDEBUG", "-Wno-deprecated-declarations"},
			flags, []string{"-isystem", b.headers}, sources)...)
	}
}

// compileCodeSigning compiles code signing, the encoder and decoder of signatures, the policies and the identity search of
// macOS's library. iOS's library lacks some of it, and knows neither the bundles of macOS nor the container's files.
func compileCodeSigning(b *builder, directory string, root string) error {
	parser, err := filepath.Glob(filepath.Join(directory, "../OSX/libsecurity_codesigning/antlr2/src/*.cpp"))
	if err != nil {
		return err
	}
	const library, utilities = "../OSX/libsecurity_codesigning/lib", "../OSX/include/security_utilities"
	flags := []string{
		"-D__STDC_WANT_LIB_EXT1__=1", "-DDTRACE_PROBES_DISABLED=1", "-fvisibility=hidden", "-include", "exports.h",
		"-I.", "-I../include", "-I../header_symlinks", "-I../header_symlinks/macOS", "-I" + library,
		"-I../OSX/libsecurity_codesigning/antlr2", "-I../OSX/include", "-I../OSX",
	}
	cxx := append(slices.Clone(flags), "-std=gnu++17", "-fvisibility-inlines-hidden", "-Wno-vla-cxx-extension")
	err = b.command(directory, nil, "dtrace", "-h", "-C", "-s", library+"/security_codesigning.d", "-o", "codesigning_dtrace.h")
	if err != nil {
		return err
	}
	return steps(
		compileObjects(flags, library+"/cscdefs.c", "../OSX/include/security_asn1/oidsattr.c", "../OSX/sec/Security/SecTrustStatusCodes.c"),
		compileObjects(cxx, slices.Concat(
			common.Filter(parser, func(file string) bool { return filepath.Base(file) != "dll.cpp" }),
			sourceFiles(library, "antlrplugin RequirementLexer RequirementParser reqmaker drmaker reqdumper reqinterp reqreader reqparser requirement Requirements SecRequirement", ".cpp"),
			sourceFiles(library, "csutilities cs cserror codedirectory cdbuilder sigblob resources dirscanner csdatabase codesign_alloc notarization legacydevid", ".cpp"),
			sourceFiles(library, "diskrep bundlediskrep machorep filediskrep singlediskrep detachedrep diskimagerep encdiskimagerep slcrep kerneldiskrep", ".cpp"),
			sourceFiles(library, "StaticCode Code SecStaticCode SecCode SecCodeHost cskernel csprocess", ".cpp"),
			sourceFiles(library, "SecCodeSigner CodeSigner signer signerutils SecCodeSignerRemote CodeSignerRemote", ".cpp"),
			sourceFiles("../OSX/libsecurity_keychain/lib", "SecIdentity SecPolicy IdentityCursor", ".cpp"),
			sourceFiles(utilities, "alloc errors cfclass cfmunge cfutilities threading globalizer hashing unix++ unixchild blob superblob macho++ endian dispatch logging sqlite++ dyldcache", ".cpp"),
			sourceFiles("../OSX/include/security_cdsa_utilities", "cssmdata", ".cpp"),
			[]string{"../OSX/utilities/entitlements.cpp"},
		)...),
		compileObjects(append(slices.Clone(cxx), "-D__ASSERT_MACROS_DEFINE_VERSIONS_WITHOUT_UNDERSCORES=1"),
			sourceFiles("../OSX/libsecurity_cms/lib", "CMSDecoder CMSEncoder CMSUtils", ".cpp")...),
		compileObjects(append(cxx, "-x", "objective-c++", "-fobjc-arc"),
			utilities+"/seccfobject.cpp", library+"/LWCRHelper.mm", library+"/remotesigner.mm"),
	)(b, directory, root)
}

// compileMessageSyntax compiles the cryptographic message syntax of macOS's library.
func compileMessageSyntax(b *builder, directory string, root string) error {
	const library = "../OSX/libsecurity_smime/lib"
	sources, err := filepath.Glob(filepath.Join(directory, library, "*.c"))
	if err != nil {
		return err
	}
	flags := []string{
		"-fvisibility=hidden", "-I.", "-I../include", "-I../codesigning", "-I../OSX", "-I../OSX/include", "-I" + library,
		"-I../OSX/include/security_asn1",
	}
	return steps(
		compileObjects(flags, sourceFiles("../OSX/include/security_asn1",
			"nsprPortX plarena secasn1d secasn1e secasn1u secport SecAsn1TimeUtils SecAsn1Coder SecAsn1Templates X509Templates keyTemplates nameTemplates nssUtils", ".c")...),
		compileObjects(append(slices.Clone(flags), "-std=c++17", "-fvisibility-inlines-hidden"),
			library+"/siginfoUtils.cpp", "../OSX/include/security_utilities/simpleprefs.cpp"),
		compileObjects(append(slices.Clone(flags), "-include", "compat.h"),
			common.Filter(sources, func(file string) bool { return filepath.Base(file) != "SecCMS.c" })...),
	)(b, directory, root)
}

func buildSecurityTool(b *builder, directory string, root string) error {
	return steps(
		compileObjects([]string{"-std=c++17", "-I.", "-I../../include", "-I../../codesigning", "-I../../OSX/include"},
			"../../OSX/libsecurity_cdsa_utils/lib/cuPem.cpp", "../../OSX/include/security_utilities/simpleprefs.cpp",
			"../../OSX/include/security_utilities/errors.cpp", "user_trust_enable.cpp"),
		compile("usr/bin/security",
			"-fobjc-arc", "-DNDEBUG", "-Wno-deprecated-declarations", "-I../../OSX", "-I../../OSX/include",
			"-I.", "-I../../include", "-I../../OSX/utilities", "-I../../OSX/sec/Security", "-include", "compat.h", "-Wl,-dead_strip",
			"security.c", "readline.c", "leaks.c", "display_error_code.c", "access_utils.c",
			"keychain_add.c", "keychain_create.c", "keychain_delete.c", "keychain_list.c", "keychain_lock.c",
			"keychain_set_settings.c", "keychain_show_info.c", "keychain_unlock.c", "keychain_utilities.c",
			"key_create.c", "identity_prefs.c", "cmsutil.c", "../../OSX/include/security_asn1/secErrorStr.c",
			"keychain_find.c", "keychain_import.c", "keychain_export.m", "identity_find.m", "trusted_cert_add.c",
			"trusted_cert_dump.c", "trusted_cert_utils.c", "trusted_cert_ssl.m", "trust_settings_impexp.c",
			"verify_cert.c", "authz.c", "requirement.c", "../../OSX/utilities/fileIo.c", "../../OSX/sec/Security/SecBase64.c",
			"../../OSX/libsecurity_cdsa_utils/lib/cuEnc64.c", "cuPem.o", "simpleprefs.o", "errors.o", "user_trust_enable.o", "smartcards.m",
			"-lc++", "-framework", "Security", "-framework", "Foundation", "-framework", "CoreFoundation", "-framework", "Network"),
	)(b, directory, root)
}
