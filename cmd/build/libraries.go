package main

import (
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

var (
	freebsdSource = gitSource("freebsd-src-13.2.0", "https://github.com/freebsd/freebsd-src.git", "release/13.2.0",
		"sys/kern/subr_sbuf.c", "sys/kern/subr_prf.c", "sys/sys/ctype.h")
	// libxml2, libxslt and libexslt are built from Apple's sources of the releases whose headers the SDK has. Their
	// sources include private headers of dyld, for the release a program was linked for, and of ICU, whose converters the
	// host's libicucore has.
	dyldSource = gitSource("dyld-1378", "https://github.com/apple-oss-distributions/dyld.git", "dyld-1378", "include/mach-o/dyld_priv.h")
	icuSource  = gitSource("ICU-76142.5.1.200", "https://github.com/apple-oss-distributions/ICU.git", "ICU-76142.5.1.200",
		"icu/icu4c/source/common/unicode")
	caSource = archiveSource("cacert-2026-12-03", "https://curl.se/ca/cacert-2026-12-03.pem", "e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12")
)

var libraries = []pkg{
	{
		name:  "libsysmon",
		build: library("/usr/lib/libsysmon.dylib", append(ownSource, "sysmon.c")...),
		ship:  []string{"usr/lib/libsysmon.dylib"},
	},
	{
		name:   "bzip2",
		source: appleSource("bzip2-49"),
		build:  xcode("bzip2", []string{"libbz2.dylib", "bzip2", "bzip2recover", "Scripts and Documentation"}),
		ship:   []string{"usr/bin/*", "usr/lib/libbz2*"},
	},
	{
		name:   "zlib",
		source: appleSource("zlib-100.120.1"),
		build:  xcode("zlib", []string{"libz"}, "GCC_PREPROCESSOR_DEFINITIONS=USE_MMAP"),
		ship:   []string{"usr/lib/libz*"},
	},
	{
		name:   "libmd",
		source: libmdSource,
		build:  xcode("libmd", []string{"libmd"}),
		ship:   []string{"usr/lib/libmd.dylib"},
	},
	{
		name:   "libxo",
		source: libxoSource,
		build: steps(
			configure("--prefix=/usr", "--disable-gettext"),
			library("/usr/lib/libxo.dylib", `-DXO_ENCODERDIR="/usr/lib/libxo/encoder"`, "-I.",
				"libxo/libxo.c", "libxo/xo_encoder.c", "libxo/xo_syslog.c", "-lutil"),
		),
		ship: []string{"usr/lib/libxo.dylib"},
	},
	{
		// macOS has the sbuf library of FreeBSD with an usbuf_ prefix, which iOS hosts before 17 lack.
		name:   "libsbuf",
		source: freebsdSource,
		build: library("/usr/lib/libsbuf.dylib", "-Wl,-exported_symbol,_usbuf_*", "-Iinclude", "-D__FBSDID(id)=",
			"-D__predict_false(e)=__builtin_expect((e), 0)", "-Droundup2(x, y)=(((x) + ((y) - 1)) & ~((y) - 1))",
			"sys/kern/subr_sbuf.c", "sys/kern/subr_prf.c"),
		ship: []string{"usr/lib/libsbuf.dylib"},
	},
	{
		name:   "libarchive",
		source: archiveSource("libarchive-3.8.11", "https://github.com/libarchive/libarchive/releases/download/v3.8.11/libarchive-3.8.11.tar.xz", "a3dc0872b1b39da34dc18ef1b944f0f11ffd37425d70ae04be679279f1cf43d2"),
		build: steps(
			autotools(
				"--prefix=/usr", "--disable-shared", "--enable-bsdtar=static", "--enable-bsdcpio=static",
				"--enable-bsdcat=static", "--disable-bsdunzip", "--without-openssl", "--without-nettle",
				"--without-mbedtls", "--without-lz4", "--without-zstd", "--without-xml2",
				// The liblzma of iOS hosts before 17 lacks the multithreaded encoder.
				"ac_cv_lzma_has_mt=no",
			),
			symlink("bsdtar", "usr/bin/tar"),
			symlink("bsdcpio", "usr/bin/cpio"),
		),
		ship: []string{"usr/bin/bsdtar", "usr/bin/tar", "usr/bin/bsdcpio", "usr/bin/cpio"},
	},
	{
		name:   "libxar",
		source: appleSource("xar-503"),
		build: in("xar", func(b *builder, directory string, root string) error {
			return steps(
				configure("--prefix=/usr", "CPPFLAGS=-Ilib -isystem "+b.headers),
				makeTargets("lib/libxar.1.dylib", "src/ixar"),
				install("lib/libxar.1.dylib", "usr/lib/libxar.1.dylib", 0o755),
				install("src/ixar", "usr/bin/xar", 0o755),
			)(b, directory, root)
		}),
		ship: []string{"usr/lib/libxar.1.dylib", "usr/bin/xar"},
	},
	{
		name:   "ncurses",
		source: appleSource("ncurses-79"),
		build: steps(
			in("ncurses", configure(
				"--prefix=/usr", "--mandir=/usr/share/man", "--datarootdir=/usr/share", "--with-shared",
				"--without-normal", "--without-debug", "--disable-lib-suffixes", "--without-cxx-binding",
				"--without-cxx", "--without-ada", "--without-tests", "--enable-termcap", "--enable-widec",
				"--enable-ext-colors", "--disable-mixed-case", "--with-abi-version=5.4",
			)),
			execute("python3", "generate-syms.py"),
			in("ncurses", steps(makeTargets(), makeInstall)),
		),
		ship: []string{
			"usr/bin/*", "!usr/bin/ncurses5.4-config", "!usr/bin/tabs", "usr/lib/*", "!usr/lib/libmenu*",
			"usr/share/terminfo/", "usr/share/tabset/",
		},
	},
	{
		name:   "libedit",
		source: appleSource("libedit-65"),
		build:  xcode("libedit", []string{"libedit"}),
		ship:   []string{"usr/lib/libedit*"},
	},
	{
		name:   "libffi",
		source: appleSource("libffi-40"),
		build:  xcode("libffi", []string{"libffi"}, "RC_ProjectSourceVersion=40"),
		ship:   []string{"usr/lib/libffi.dylib", "usr/lib/libffi-trampolines.dylib"},
	},
	{
		name:   "libressl",
		source: archiveSource("libressl-4.3.5", "https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-4.3.5.tar.gz", "62d34978f5f78dbc639e3a8ebd9c9caac45f0965e03c6fb32896845c5e67dfb7"),
		grafts: []graft{{caSource, filepath.Base(caSource.url), "cert.pem"}},
		build: steps(
			autotools("--prefix=/usr", "--with-openssldir=/private/etc/ssl", "--disable-shared", "--disable-tests"),
			install("cert.pem", "private/etc/ssl/cert.pem", 0o644),
			installDependency,
		),
		// curl and Security.framework link the libraries statically.
		ship: []string{"private/etc/ssl/cert.pem", "private/etc/ssl/certs/", "private/etc/ssl/*.cnf"},
	},
	libreSSL22,
	libreSSL28,
	libreSSL33,
	{
		name:   "libxml2",
		source: appleSource("libxml2-39.10"),
		grafts: []graft{
			{dyldSource, "include/mach-o/dyld_priv.h", "include/mach-o/dyld_priv.h"},
			{icuSource, "icu/icu4c/source/common/unicode", "include/unicode"},
		},
		build: xcode("libxml2", []string{"libxml2", "xmllint", "xmlcatalog"},
			"SYSTEM_HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)/include",
			"OTHER_CFLAGS=$(inherited) -include $(SRCROOT)/include/dyld_releases.h"),
		ship: []string{"usr/lib/libxml2.2.dylib", "usr/bin/xmllint", "usr/bin/xmlcatalog"},
	},
	{
		name:   "libxslt",
		source: appleSource("libxslt-21.13"),
		build: func(b *builder, directory string, root string) error {
			headers, err := b.installedPath("libxml2", "usr", "include")
			if err != nil {
				return err
			}
			include := filepath.Join(b.work, "build", "libxml2", "include")
			return xcode("libxslt", []string{"libxslt", "libexslt", "xsltproc"},
				"SYSTEM_HEADER_SEARCH_PATHS=$(inherited) "+include,
				"OTHER_CFLAGS=$(inherited) -include "+filepath.Join(include, "dyld_releases.h"),
				"LIBXML2_HEADER_PATH="+headers)(b, directory, root)
		},
		ship: []string{"usr/lib/libxslt.1.dylib", "usr/lib/libexslt.0.dylib", "usr/bin/xsltproc"},
	},
	// The tools that write packages build with its library.
	{
		name:   "bomcmds",
		source: gitSource("bomcmds-1", "https://github.com/LibreDarwin/BomCmds.git", "bomcmds-1", "src/libbom", "src/lsbom", "src/mkbom"),
		build: steps(
			compile("usr/bin/lsbom", "-std=c2x", "-D_DARWIN_C_SOURCE", "-Isrc", "-Wl,-dead_strip", "src/lsbom/lsbom.c", "src/libbom/bom_read.c"),
			compile("usr/bin/mkbom", "-std=c2x", "-D_DARWIN_C_SOURCE", "-Isrc", "-Wl,-dead_strip", "src/mkbom/mkbom.c",
				"src/libbom/bom_cksum.c", "src/libbom/bom_writer.c", "src/libbom/fs_walk.c"),
		),
		ship: []string{"usr/bin/lsbom", "usr/bin/mkbom"},
	},
	libcxx,
	swiftDarwin,
	swiftSystem,
	argumentParser,
	locale,
}

// installDependency makes the static libraries and headers in root those that later packages build with.
func installDependency(b *builder, directory string, root string) error {
	return b.command(root, nil, "/bin/sh", "-ec", `mkdir -p "$0/lib"; cp -R usr/include "$0"; cp usr/lib/*.a "$0/lib"`, b.deps)
}

// MobileDevice still links the LibreSSL 2.2 ABI, including libcrypto's exports of arc4random and arc4random_buf.
var libreSSL22 = pkg{
	name:   "libressl-2.2",
	source: gitSource("libressl-portable-2.2.9", "https://github.com/libressl/portable.git", "9ce9c4d2e8e0190e47d22c8d5ab820babe830a29"),
	grafts: []graft{{gitSource("libressl-openbsd-2.2.9", "https://github.com/libressl/openbsd.git", "809294d5e45b821403c487bd614cabe8f89fb8af"), "", "openbsd"}},
	build: func(b *builder, directory string, root string) error {
		return steps(
			execute("/bin/sh", "-ec", `sed -n '/^# setup source paths/,/^# copy manpages/p' update.sh | /bin/sh -e`),
			execute("cmake", "-S", ".", "-B", "obj", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5",
				"-DCMAKE_C_COMPILER="+b.cc, "-DCMAKE_C_FLAGS="+strings.Join(b.cflags, " ")),
			execute("cmake", "--build", "obj", "--target", "crypto", "ssl", "--parallel", b.jobs),
			libreSSLLibrary("crypto", 35, "-Wl,-alias,_X509_verify_cert,_X509_verify_cert_orig", "-Wl,-reexported_symbols_list,random.exp"),
			libreSSLLibrary("ssl", 35, filepath.Join(root, "usr/lib/libcrypto.35.dylib")),
		)(b, directory, root)
	},
	ship: []string{"usr/lib/*.dylib"},
}

// Apple exports the original LibreSSL entry points under legacy names alongside its CommonCrypto versions.
var libreSSLLegacyAliases = []string{"-Wl,-alias,_SHA256_Init,_SHA256_Init_legacy", "-Wl,-alias,_SHA256_Transform,_SHA256_Transform_legacy"}

var libreSSL28 = pkg{
	name:   "libressl-2.8",
	source: gitSource("libressl-portable-2.8.3", "https://github.com/libressl/portable.git", "e9a8c2d292d665e481322f9c8c10c96753299705"),
	grafts: []graft{{gitSource("libressl-openbsd-2.8.3", "https://github.com/libressl/openbsd.git", "0fc41ea005912a273e7de8a691f9d0ec475fcc31"), "", "openbsd"}},
	build: func(b *builder, directory string, root string) error {
		return steps(
			// The first part of upstream update.sh checks out the moving OPENBSD_6_4 branch.
			execute("/bin/sh", "-ec", `sed -n '/^# setup source paths/,$p' update.sh | /bin/sh -e`),
			execute("cmake", "-S", ".", "-B", "obj", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5", "-DLIBRESSL_SKIP_INSTALL=ON",
				"-DLIBRESSL_APPS=OFF", "-DLIBRESSL_TESTS=OFF", "-DENABLE_ASM=OFF", "-DOPENSSLDIR=/private/etc/ssl",
				"-DCMAKE_C_COMPILER="+b.cc, "-DCMAKE_C_FLAGS="+strings.Join(b.cflags, " ")),
			execute("cmake", "--build", "obj", "--target", "crypto", "ssl", "tls", "--parallel", b.jobs),
			libreSSLLibrary("crypto", 44, libreSSLLegacyAliases...),
			libreSSLLibrary("ssl", 46, filepath.Join(root, "usr/lib/libcrypto.44.dylib")),
			libreSSLLibrary("tls", 18, filepath.Join(root, "usr/lib/libcrypto.44.dylib"), filepath.Join(root, "usr/lib/libssl.46.dylib")),
		)(b, directory, root)
	},
	ship: []string{"usr/lib/*.dylib"},
}

// The version of openssl(1) in macOS, and of the library that the libssh2 of Xcode links.
var libreSSL33 = pkg{
	name:   "libressl-3.3",
	source: archiveSource("libressl-3.3.6", "https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-3.3.6.tar.gz", "3f28849365e1190db2baf9014ff9686012c25b1ca6df8b3a085f789e24fe4b9a"),
	build: func(b *builder, directory string, root string) error {
		return steps(
			execute("cmake", "-S", ".", "-B", "obj", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5", "-DLIBRESSL_TESTS=OFF",
				"-DENABLE_ASM=OFF", "-DOPENSSLDIR=/private/etc/ssl", "-DCMAKE_C_COMPILER="+b.cc, "-DCMAKE_C_FLAGS="+strings.Join(b.cflags, " ")),
			execute("cmake", "--build", "obj", "--target", "openssl", "--parallel", b.jobs),
			libreSSLLibrary("crypto", 46, libreSSLLegacyAliases...),
			install("obj/apps/openssl/openssl", "usr/bin/openssl", 0o755),
		)(b, directory, root)
	},
	ship: []string{"usr/lib/libcrypto.46.dylib", "usr/bin/openssl"},
}

func libreSSLLibrary(name string, major int, arguments ...string) recipe {
	installName := "/usr/lib/lib" + name + "." + strconv.Itoa(major) + ".dylib"
	version := strconv.Itoa(major + 1)
	current := version + ".1"
	var omit []string
	if major == 35 {
		current = version
		if name == "crypto" {
			// Only Apple's libcrypto integrates TrustEvaluationAgent.
			omit = []string{"_X509_TEA_is_enabled", "_X509_TEA_set_state"}
		}
	}
	return func(b *builder, directory string, root string) error {
		exports, err := b.writeExports(directory, name+".exports", installName, omit...)
		if err != nil {
			return err
		}
		return compile(installName, slices.Concat([]string{
			"-dynamiclib", "-install_name", installName, "-current_version", current, "-compatibility_version", version,
			"-Wl,-dead_strip,-fatal_warnings", "-Wl,-force_load,obj/" + name + "/lib" + name + ".a", "-Wl,-exported_symbols_list," + exports,
		}, arguments)...)(b, directory, root)
	}
}
