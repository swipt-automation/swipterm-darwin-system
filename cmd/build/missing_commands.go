package main

import (
	"path/filepath"
	"slices"
	"strings"
)

var missingCommands = []pkg{
	{
		name:   "tcl",
		source: appleSource("tcl-152"),
		build:  buildTcl,
		ship: []string{
			"usr/bin/tclsh", "usr/bin/tclsh8.5", "usr/bin/expect", "usr/lib/libtcl*.dylib",
			"System/Library/Frameworks/Tcl.framework/",
			"!System/Library/Frameworks/Tcl.framework/Versions/8.5/Resources/Documentation/",
			"System/Library/Tcl/8.5/",
		},
	},
	{
		name:  "pkgbuild",
		build: buildPackageBuilder,
		ship:  []string{"usr/bin/pkgbuild"},
	},
	{
		name:  "productsign",
		build: buildProductSigner,
		ship:  []string{"usr/bin/productsign"},
	},
	{
		name:  "installer",
		build: buildInstaller,
		ship:  []string{"usr/sbin/installer"},
	},
}

func buildTcl(b *builder, directory string, root string) error {
	const framework = "System/Library/Frameworks/Tcl.framework/Versions/8.5"
	environment := slices.Clone(b.compilerEnvironment())
	for i, variable := range environment {
		// The configure scripts are older than C99.
		if strings.HasPrefix(variable, "CFLAGS=") {
			environment[i] += " -std=gnu89 -Wno-implicit-int -Wno-implicit-function-declaration -Wno-incompatible-function-pointer-types -Wno-int-conversion"
		}
	}
	makefile := func(subdirectory string, arguments ...string) recipe {
		return func(b *builder, directory string, root string) error {
			return b.command(filepath.Join(directory, subdirectory), environment, "make", arguments...)
		}
	}
	core := []string{
		"PREFIX=/usr", "INSTALL_PATH=/System/Library/Frameworks", "MANDIR=/usr/share/man", "INSTALL_ROOT=" + root,
		"SYMROOT=" + filepath.Join(directory, ".sym"), "OBJROOT=" + filepath.Join(directory, ".obj"),
		"TCL_PACKAGE_PATH=~/Library/Tcl /Library/Tcl /System/Library/Tcl ~/Library/Frameworks /Library/Frameworks /System/Library/Frameworks",
		"TCL_MODULE_PATH=~/Library/Tcl /Library/Tcl /System/Library/Tcl",
	}
	generic := filepath.Join(directory, "tcl/tcl/generic")
	return steps(
		makefile("tcl/tcl/macosx", append([]string{"deploy"}, core...)...),
		makefile("tcl/tcl/macosx", append([]string{"install-deploy"}, core...)...),
		execute("mkdir", "-p", filepath.Join(root, "usr/lib")),
		symlink("../../"+framework+"/Tcl", "usr/lib/libtcl8.5.dylib"),
		symlink("libtcl8.5.dylib", "usr/lib/libtcl.dylib"),
		in("tcl_ext/expect/expect", steps(
			func(b *builder, directory string, root string) error {
				return b.command(directory, environment, "/bin/sh", "./configure", "--build=arm-apple-darwin",
					"--prefix=/usr", "--libdir=/System/Library/Tcl/8.5", "--mandir=/usr/share/man", "--no-recursion", "--enable-threads",
					"--with-tcl="+filepath.Join(root, framework), "--with-tclinclude="+generic)
			},
			makefile(".", "bin_BINARIES=expect"),
			makefile(".", "install-binaries", "bin_BINARIES=expect", "DESTDIR="+root),
		)),
	)(b, directory, root)
}

func buildPackageBuilder(b *builder, directory string, root string) error {
	arguments, err := packageWriter(b)
	if err != nil {
		return err
	}
	for _, source := range []string{"package.m", "payload.c", "signature.c"} {
		arguments = append(arguments, filepath.Join(b.system("frameworks/PackageKit"), source))
	}
	for _, source := range []string{"signature.m", "xml.m"} {
		arguments = append(arguments, filepath.Join(b.system("packages/productbuild"), source))
	}
	return compileArchiver("usr/bin/pkgbuild", append(arguments, "-iquote", b.system("packages"), "main.m", "components.m", "package_info.m")...)(b, directory, root)
}

func buildProductSigner(b *builder, directory string, root string) error {
	arguments, err := packageWriter(b)
	if err != nil {
		return err
	}
	return compileArchiver("usr/bin/productsign", append(arguments, "-iquote", b.system("packages"),
		filepath.Join(b.system("packages/productbuild"), "signature.m"), "main.m")...)(b, directory, root)
}

func buildInstaller(b *builder, directory string, root string) error {
	packageKit := b.system("frameworks/PackageKit")
	arguments := slices.Concat(ownSource, []string{
		"-fobjc-arc", "-Wno-deprecated-declarations", "-iquote", ".", "-iquote", packageKit,
		"-iquote", filepath.Dir(packageKit), "main.m", "distribution.m", "-lxar", "-lcompression",
		"-framework", "Security", "-framework", "CoreServices", "-framework", "JavaScriptCore",
		"-framework", "Foundation", "-framework", "CoreFoundation",
	})
	for _, source := range []string{
		"package.m", "version.m", "request.m", "client.m", "install.m", "receipt.m", "bom.m", "shove.c", "payload.c", "extract.c", "signature.c",
	} {
		arguments = append(arguments, filepath.Join(packageKit, source))
	}
	return steps(
		execute("/bin/sh", "-ec", "xxd -i < choices.js > choices.inc"),
		compileArchiver("usr/sbin/installer", arguments...),
	)(b, directory, root)
}
