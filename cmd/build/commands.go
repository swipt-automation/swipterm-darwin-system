package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

var (
	directoryFiles     = appleSource("files-974.120.2")
	ioKitUserSource    = appleSource("IOKitUser-100231.120.3")
	tiffUtilSource     = gitSource("akcmds-f1be848c", "https://github.com/Remorix/AKCmds.git", "f1be848c53e9c8545c6dcea75451d7ab4914e551", "tiffutil")
	launchServicesPath = "System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/"
)

// The commands of /usr/bin that, as on macOS, run the tool of the same name from the selected developer directory;
// /usr/bin/xcrun and /usr/bin/xcode-select are the same program.
var developerTools = []string{
	"DeRez", "GetFileInfo", "ResMerger", "Rez", "SetFile", "SplitForks", "actool", "agvtool", "ar", "as", "asa",
	"atos", "bison", "bm4", "c++", "c++filt", "c89", "c99", "cc", "clang", "clang++", "clangd", "cmpdylib",
	"codesign_allocate", "cpp", "ctags", "ctf_insert", "desdp", "devicectl", "dsymutil", "dwarfdump",
	"dyld_info", "filtercalltree", "flex", "flex++", "g++", "gatherheaderdoc", "gcc", "gcov", "genstrings",
	"git", "git-receive-pack", "git-shell", "git-upload-archive", "git-upload-pack", "gm4", "gnumake", "gperf",
	"hdxml2manxml", "headerdoc2html", "heap", "ibtool", "ictool", "indent", "install_name_tool", "kmutil", "ld",
	"leaks", "lex", "libtool", "lipo", "lldb", "llvm-g++", "llvm-gcc", "lorder", "m4", "make", "malloc_history",
	"mig", "nm", "nmedit", "objdump", "opendiff", "otool", "pagestuff", "pip3", "python3", "ranlib",
	"resolveLinks", "rpcgen", "sample", "sdef", "sdp", "segedit", "size", "sourcekit-lsp", "stapler",
	"stringdups", "strings", "strip", "swift", "swiftc", "symbols", "unifdef", "unifdefall", "vmmap", "vtool",
	"xcdebug", "xcodebuild", "xcscontrol", "xcsdiagnose", "xctrace", "xed", "xml2man", "yacc",
}

func ownCommand(name string, arguments ...string) pkg {
	return pkg{
		name:  name,
		build: compile("usr/bin/"+name, slices.Concat(ownSource, []string{name + ".c"}, arguments)...),
		ship:  []string{"usr/bin/" + name},
	}
}

var commands = []pkg{
	{
		name:   "file_cmds",
		source: appleSource("file_cmds-479"),
		build: steps(
			xcode("file_cmds", []string{
				"chflags", "chgrp", "chmod", "chown", "cksum", "compress", "cp", "dd", "df", "du", "gzip",
				"install", "link", "ln", "ls", "mkdir", "mkfifo", "mknod", "mv", "pathchk", "pax", "readlink",
				"rm", "rmdir", "shar", "stat", "sum", "touch", "truncate", "uncompress", "unlink", "xattr",
			}),
			// Xcode replaces the gzip inode when signing, after the project's link phase.
			hardlinks("usr/bin/gzip", "usr/bin/gunzip", "usr/bin/gzcat", "usr/bin/zcat"),
		),
		ship: []string{"bin/*", "sbin/*", "usr/bin/*", "usr/sbin/*"},
	},
	{
		name:   "mtree",
		source: appleSource("file_cmds-479"),
		build:  xcode("file_cmds", []string{"mtree"}, "HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)/mtree", "OTHER_LDFLAGS="),
		ship:   []string{"usr/sbin/mtree"},
	},
	{
		name:   "shell_cmds",
		source: appleSource("shell_cmds-329"),
		build: steps(
			xcode("shell_cmds", []string{
				"apply", "basename", "date", "dirname", "echo", "env", "expr", "false", "find", "getopt", "hexdump",
				"hostname", "id", "jot", "kill", "killall", "locate", "locate.bigram", "locate.code", "lockf", "logname", "mktemp", "nice", "nohup",
				"path_helper", "printenv", "printf", "pwd", "realpath", "renice", "script", "seq", "shlock", "sleep",
				"stdbuf", "tee", "test", "time", "true", "uname", "users", "w", "what", "whereis",
				"which", "who", "xargs", "yes",
			}),
			projectScript("xcodescripts/install-files.sh", "TARGET_NAME=All_OSX"),
		),
		ship: []string{"bin/*", "usr/bin/*", "usr/libexec/path_helper", "usr/libexec/locate.*", "private/etc/locate.rc"},
	},
	{
		name:   "text_cmds",
		source: appleSource("text_cmds-199"),
		build: steps(
			xcode("text_cmds", []string{
				"banner", "bintrans", "cat", "col", "colrm", "column", "comm", "csplit", "cut", "ed", "expand",
				"fmt", "fold", "grep", "head", "join", "jq", "lam", "look", "md5", "nl", "paste", "pr", "rev", "rs",
				"sed", "sort", "split", "tail", "tr", "ul", "unexpand", "uniq", "unvis", "vis", "wc",
			}),
			projectScript("xcodescripts/grep_variant_links.sh"),
			projectScript("xcodescripts/md5_variant_links.sh"),
			hardlinks("usr/bin/bintrans", "usr/bin/base64", "usr/bin/uudecode", "usr/bin/uuencode", "usr/bin/b64decode", "usr/bin/b64encode"),
		),
		ship: []string{"bin/*", "sbin/*", "usr/bin/*"},
	},
	{
		name:   "adv_cmds",
		source: appleSource("adv_cmds-237"),
		build: steps(
			xcode("adv_cmds", []string{"gencat", "last", "locale", "localedef", "pkill", "ps", "stty", "tabs", "tty", "whois"}),
			install(".sym/Release/ps", "bin/ps", 0o755|fs.ModeSetuid),
			hardlinks("usr/bin/pkill", "usr/bin/pgrep"),
		),
		ship: []string{"bin/ps", "bin/stty", "usr/bin/*"},
	},
	{
		name:   "system_cmds",
		source: appleSource("system_cmds-1042.120.1"),
		build: xcode("system_cmds", []string{
			"arch", "machine", "getconf", "hostinfo", "mkfile", "nologin", "pagesize", "sync", "sysctl", "vm_stat", "wait4path",
		}),
		ship: []string{"bin/sync", "bin/wait4path", "sbin/nologin", "usr/bin/*", "usr/sbin/mkfile", "usr/sbin/sysctl"},
	},
	{
		name:   "account_tools",
		source: appleSource("system_cmds-1042.120.1"),
		build: steps(
			compile("usr/bin/chpass", "-std=gnu2x", "-I.", "-framework", "CoreFoundation",
				"chpass/chpass.c", "chpass/edit.c", "chpass/field.c", "chpass/table.c", "chpass/util.c",
				"chpass/open_directory.c", "local.c"),
			hardlinks("usr/bin/chpass", "usr/bin/chsh", "usr/bin/chfn"),
			compile("usr/bin/passwd", "-std=gnu2x", "-framework", "CoreFoundation", "passwd/passwd.c", "local_passwd.c"),
		),
		ship: []string{"usr/bin/*"},
	},
	{
		name:   "basic_cmds",
		source: appleSource("basic_cmds-70"),
		build:  xcode("basic_cmds", []string{"mesg", "write"}),
		ship:   []string{"usr/bin/*"},
	},
	{
		name:   "misc_cmds",
		source: appleSource("misc_cmds-45"),
		build:  xcode("misc_cmds", []string{"cal", "leave", "ncal", "tsort", "units"}),
		ship:   []string{"usr/bin/*", "usr/share/misc/units.lib"},
	},
	{
		name:   "patch_cmds",
		source: appleSource("patch_cmds-75"),
		build:  xcode("patch_cmds", []string{"cmp", "diff", "diff3", "diffstat", "patch", "sdiff"}),
		ship:   []string{"usr/bin/*"},
	},
	{
		name:   "logger",
		source: appleSource("remote_cmds-308"),
		build:  xcode("remote_cmds", []string{"logger"}),
		ship:   []string{"usr/bin/logger"},
	},
	{
		name:   "awk",
		source: appleSource("awk-40"),
		build:  xcode("awk", []string{"awk"}),
		ship:   []string{"usr/bin/awk"},
	},
	{
		name:   "less",
		source: appleSource("less-50"),
		build:  steps(xcode("less", []string{"less", "lessecho", "lesskey"}), hardlinks("usr/bin/less", "usr/bin/more")),
		ship:   []string{"usr/bin/*"},
	},
	{
		name:   "bash",
		source: appleSource("bash-144"),
		build:  xcode("bash", []string{"bash"}),
		ship:   []string{"bin/bash", "private/etc/bashrc", "private/etc/profile"},
	},
	{
		name:   "zsh",
		source: appleSource("zsh-118"),
		build: func(b *builder, directory string, root string) error {
			return steps(
				in("zsh", steps(
					configure(
						"--prefix=/usr", "--bindir=/bin", "--with-tcsetpgrp", "--enable-multibyte", "--enable-unicode9",
						"--enable-max-function-depth=700", "--disable-dynamic", "--disable-gdbm", "--disable-pcre",
						"CPPFLAGS=-DUSE_GETCWD -isystem "+b.headers,
					),
					linkZshModules,
					makeTargets("prep"),
					makeTargets(),
					makeInstall,
				)),
				install("zprofile", "private/etc/zprofile", 0o644),
				install("zshrc", "private/etc/zshrc", 0o644),
			)(b, directory, root)
		},
		ship: []string{"bin/zsh", "usr/share/zsh/", "!usr/share/zsh/5.9/scripts/newuser", "private/etc/zprofile", "private/etc/zshrc"},
	},
	{
		name:   "dash",
		source: archiveSource("dash-0.5.13.6", "http://gondor.apana.org.au/~herbert/dash/files/dash-0.5.13.6.tar.gz", "26aac476f476cef391c600cb064417d82a5465d8fc7c4fd56158c276e86538c1"),
		build:  autotools("--prefix=/usr", "--bindir=/bin"),
		ship:   []string{"bin/dash"},
	},
	{
		name:   "ditto",
		source: gitSource("darling-50579a09", "https://github.com/darlinghq/darling.git", "50579a09a3fe15e34b2dc660cacd26ca75ed1bec", "src/ditto"),
		build:  compileArchiver("usr/bin/ditto", "src/ditto/ditto.c"),
		ship:   []string{"usr/bin/ditto"},
	},
	{
		name: "xip",
		build: func(b *builder, directory string, root string) error {
			packageKit := b.system("frameworks", "PackageKit")
			return compileArchiver("usr/bin/xip", append(ownSource, "-Wno-deprecated-declarations", "-iquote", packageKit, "xip.c", filepath.Join(packageKit, "payload.c"),
				"-I../libxar/xar/include", "-lxar", "-lcompression", "-framework", "Security", "-framework", "CoreFoundation")...)(b, directory, root)
		},
		ship: []string{"usr/bin/xip"},
	},
	{
		name:   "bomcmds",
		source: gitSource("bomcmds-1", "https://github.com/LibreDarwin/BomCmds.git", "bomcmds-1", "src/libbom", "src/lsbom", "src/mkbom"),
		build: steps(
			compile("usr/bin/lsbom", "-std=c2x", "-D_DARWIN_C_SOURCE", "-Isrc", "-Wl,-dead_strip", "src/lsbom/lsbom.c", "src/libbom/bom_read.c"),
			compile("usr/bin/mkbom", "-std=c2x", "-D_DARWIN_C_SOURCE", "-Isrc", "-Wl,-dead_strip", "src/mkbom/mkbom.c",
				"src/libbom/bom_btree.c", "src/libbom/bom_cksum.c", "src/libbom/bom_writer.c", "src/libbom/fs_walk.c"),
		),
		ship: []string{"usr/bin/lsbom", "usr/bin/mkbom"},
	},
	{
		name:   "pkgutil",
		source: gitSource("darling-installer-c95fb2af", "https://github.com/darlinghq/darling-installer.git", "c95fb2af16babef6284eb853e6f24c8f1a7a8df7", "src"),
		build: in("src", compile("usr/sbin/pkgutil", "-std=c++14", "-I.", "-Dmain_pkgutil=main", `-DRECEIPTS_DIR="/private/var/db/receipts"`,
			"main-pkgutil.cpp", "pkg/ReceiptsDb.cpp", "archive/FileReader.cpp",
			"bom/BOMBTree.cpp", "bom/BOMFilesBTree.cpp", "bom/BOMStore.cpp",
			"-lc++", "-framework", "CoreFoundation", "-Wl,-dead_strip")),
		ship: []string{"usr/sbin/pkgutil"},
	},
	{
		name:   "rsync",
		source: appleSource("rsync-184"),
		build:  xcode("rsync", []string{"openrsync"}),
		ship:   []string{"usr/bin/rsync"},
	},
	{
		name:   "zip",
		source: appleSource("zip-33"),
		build: func(b *builder, directory string, root string) error {
			flags := strings.Join(b.cflags, " ")
			unzip := filepath.Join(directory, "unzip", "unzip60")
			// unix/Makefile has no .PHONY, and INSTALL satisfies the install target on case-insensitive file systems.
			err := os.Remove(filepath.Join(unzip, "INSTALL"))
			if err != nil {
				return err
			}
			targets := []string{"CC=" + b.cc, "prefix=" + filepath.Join(root, "usr"), "MANDIR=" + filepath.Join(root, "usr/share/man/man1")}
			err = b.command(unzip, nil, "make", append(targets, "-f", "unix/Makefile", "macosx", "install",
				"LOC=-I"+unzip+" "+flags, "LD="+b.cc+" "+flags, "STRIP=true")...)
			if err != nil {
				return err
			}
			zip := filepath.Join(directory, "zip", "zip30")
			// This file keeps the makefile from running a configure script, which takes the SDK for one without memset(3).
			err = os.WriteFile(filepath.Join(zip, "flags"), nil, 0o644)
			if err != nil {
				return err
			}
			return b.command(zip, nil, "make", append(targets, "-f", "unix/Makefile", "generic", "install",
				"LOCAL_ZIP=-DLARGE_FILE_SUPPORT "+flags, "BIND="+b.cc+" "+flags, "INSTALL_PROGRAM=install", "LFLAGS2=")...)
		},
		ship: []string{"usr/bin/*"},
	},
	{
		name:   "curl",
		source: appleSource("curl-166.0.0.0.1"),
		build: func(b *builder, directory string, root string) error {
			return in("curl", autotools(
				"--prefix=/usr", "--disable-static", "--with-openssl="+b.deps, "--with-ca-bundle=/etc/ssl/cert.pem",
				"--with-zlib", "--without-libpsl", "--without-brotli", "--without-zstd", "--without-nghttp2",
				"--without-libidn2", "--without-librtmp", "--without-gssapi", "--disable-ldap", "--disable-ldaps",
				"LDFLAGS="+strings.Join(b.cflags, " ")+" -L"+filepath.Join(b.deps, "lib")+" -Wl,-not_for_dyld_shared_cache",
			))(b, directory, root)
		},
		ship: []string{"usr/bin/curl", "usr/lib/libcurl*"},
	},
	{
		name:   "sudo",
		source: archiveSource("sudo-1.9.17p2", "https://www.sudo.ws/dist/sudo-1.9.17p2.tar.gz", "4a38a1ab3adb1199257edc2a7c4a2bd714665eb605b04368843b06dada2cfcfb"),
		// The runtime authenticates through getpwnam(3) and crypt(3), so sudo needs neither PAM nor BSD authentication, and
		// with the sudoers policy linked in it loads no plugin.
		build: autotools(
			"--prefix=/usr", "--sysconfdir=/private/etc", "--libexecdir=/usr/libexec",
			"--with-rundir=/private/var/run/sudo", "--with-vardir=/private/var/db/sudo",
			"--without-pam", "--without-bsdauth", "--without-sendmail", "--disable-root-mailer", "--with-env-editor",
			"--disable-shared", "--enable-static-sudoers", "--disable-intercept", "--disable-log-server",
			"--disable-log-client", "--disable-nls",
			// openpty(3) is declared in util.h, not in the FreeBSD libutil.h among the private headers; pipe2(2) and
			// dup3(2) are newer than the deployment target.
			"ac_cv_header_libutil_h=no", "ac_cv_func_pipe2=no", "ac_cv_func_dup3=no",
		),
		ship: []string{"usr/bin/sudo", "usr/bin/sudoedit", "usr/sbin/visudo"},
	},
	{
		name: "su",
		// This pre-PAM release uses crypt(3), backed by the container's local directory.
		source: appleSource("shell_cmds-18"),
		build:  compile("usr/bin/su", "-std=gnu17", "su/su.c"),
		ship:   []string{"usr/bin/su"},
	},
	{
		name:   "iconv",
		source: appleSource("libiconv-115.120.2"),
		build:  compile("usr/bin/iconv", "iconv/iconv.c", "-liconv"),
		ship:   []string{"usr/bin/iconv"},
	},
	{
		name:   "dtrace",
		source: appleSource("dtrace-413"),
		build: steps(
			xcode("dtrace", []string{"dtrace"}, "RC_ProjectName=dtrace_host"),
			install("scripts/dt_cpp.h", "usr/lib/dtrace/dt_cpp.h", 0o644),
		),
		ship: []string{"usr/sbin/dtrace", "usr/lib/dtrace/dt_cpp.h"},
	},
	{
		name:   "network_cmds",
		source: appleSource("network_cmds-741.100.2"),
		build: steps(
			linkNetworkHeaders,
			// The guest uid can be zero even though iOS only permits datagram ICMP.
			// Use the unprivileged ping paths and omit traceroute, which requires raw sockets.
			xcode("network_cmds", []string{"arp", "ifconfig", "netstat", "ping", "ping6", "route"},
				"HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)/include", "OTHER_CFLAGS=$(inherited) -DPRIVATE",
				"OTHER_LDFLAGS=$(inherited) -Wl,-dead_strip_dylibs"),
		),
		ship: []string{"sbin/*", "usr/sbin/*"},
	},
	{
		name:   "ioreg",
		source: appleSource("IOKitTools-125"),
		grafts: []graft{
			{ioKitUserSource, "IOKitLibPrivate.h", "include/IOKit/IOKitLibPrivate.h"},
			{xnuSource, "iokit/IOKit/IOKitKeysPrivate.h", "include/IOKit/IOKitKeysPrivate.h"},
		},
		build: xcode("IOKitTools", []string{"ioreg"}, "HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)/include"),
		ship:  []string{"usr/sbin/ioreg"},
	},
	{
		name:   "scutil",
		source: appleSource("configd-888.60.2"),
		build: steps(
			execute("mkdir", "include"),
			execute("ln", "-s", "../SystemConfiguration.fproj", "include/SystemConfiguration"),
			compile("usr/sbin/scutil",
				"-DSCUTIL_READ_ONLY=1", "-Wno-deprecated-declarations", "-idirafter", "include",
				"-ISystemConfiguration.fproj", "-Inwi", "-Idnsinfo", "-IPlugins/common",
				"Plugins/common/IPMonitorControlPrefs.c", "Plugins/common/InterfaceNamerControlPrefs.c",
				"scutil.tproj/cache.c", "scutil.tproj/commands.c", "scutil.tproj/dictionary.c",
				"scutil.tproj/nc.c", "scutil.tproj/notifications.c", "scutil.tproj/prefs.c",
				"scutil.tproj/scutil.c", "scutil.tproj/session.c", "scutil.tproj/tests.c",
				"-Wl,-dead_strip", "-ledit", "-framework", "CoreFoundation", "-framework", "SystemConfiguration"),
		),
		ship: []string{"usr/sbin/scutil"},
	},
	{
		name:   "DSTools",
		source: forkSource("DSTools"),
		grafts: []graft{
			{directoryFiles, "private/etc/rpc", "rpc"},
		},
		build: steps(
			compile("usr/bin/dsmemberutil", "dsmbrutil/dsmbrutil.c"),
			compile("usr/bin/dscacheutil", "-std=gnu17", "-Wno-deprecated-non-prototype", "dscacheutil/dscacheutil.m", "dscacheutil/getrpcent.c"),
			install("rpc", "private/etc/rpc", 0o644),
		),
		ship: []string{"usr/bin/dsmemberutil", "usr/bin/dscacheutil", "private/etc/rpc"},
	},
	{
		name:   "caffeinate",
		source: appleSource("PowerManagement-1846.120.8.0.1"),
		build:  compile("usr/bin/caffeinate", "caffeinate/caffeinate.c", "-framework", "IOKit", "-framework", "CoreFoundation"),
		ship:   []string{"usr/bin/caffeinate"},
	},
	{
		name:   "defaults",
		source: forkSource("foundation_cmds"),
		build:  compile("usr/bin/defaults", "-fobjc-arc", "defaults/defaults.m", "-framework", "Foundation", "-framework", "CoreFoundation"),
		ship:   []string{"usr/bin/defaults"},
	},
	{
		name:   "PlistBuddy",
		source: gitSource("PlistBuddy-13cb78b0", "https://github.com/LibreDarwin/PlistBuddy.git", "13cb78b0cc7636ec6277fe675a37e4f3d1b6e767", "src/PlistBuddy.c"),
		build:  compile("usr/libexec/PlistBuddy", "src/PlistBuddy.c", "-framework", "CoreFoundation"),
		ship:   []string{"usr/libexec/PlistBuddy"},
	},
	{
		name:   "plutil",
		source: gitSource("swift-corelibs-foundation-a8b50edd", "https://github.com/swiftlang/swift-corelibs-foundation.git", "a8b50edda6d730571f491f5889bace2c6d4fece4", "Sources/plutil"),
		build: func(b *builder, directory string, root string) error {
			directory = filepath.Join(directory, "Sources/plutil")
			sources, err := filepath.Glob(filepath.Join(directory, "*.swift"))
			if err != nil {
				return err
			}
			return b.swiftc(directory, filepath.Join(root, "usr/bin/plutil"), append([]string{
				"-emit-executable", "-D", "FOUNDATION_FRAMEWORK", "-import-objc-header", "CoreFoundationSPI.h",
			}, sources...)...)
		},
		ship: []string{"usr/bin/plutil"},
	},
	{
		name:   "iconutil",
		source: gitSource("darling-iconutil-50579a09", "https://github.com/darlinghq/darling.git", "50579a09a3fe15e34b2dc660cacd26ca75ed1bec", "src/buildtools/iconset2icns.c"),
		build: func(b *builder, directory string, root string) error {
			return compile("usr/bin/iconutil", "-iquote", b.system("frameworks"), "iconutil.m", "-fobjc-arc",
				"-framework", "Foundation", "-framework", "CoreGraphics", "-framework", "ImageIO")(b, directory, root)
		},
		ship: []string{"usr/bin/iconutil"},
	},
	{
		name:   "tiffutil",
		source: gitSource("libtiff-4.4.0", "https://gitlab.com/libtiff/libtiff.git", "b6a17e567f143fab49734a9e09e5bafeb6f97354"),
		grafts: []graft{
			{tiffUtilSource, "tiffutil/tiffutil.m", "tiffutil.m"},
			{tiffUtilSource, "tiffutil/tiffdump_wrapper.c", "tiffdump_wrapper.c"},
			{tiffUtilSource, "tiffutil/overlay/libtiff/tif_print_apple.inc", "libtiff/tif_print_apple.inc"},
		},
		build: func(b *builder, directory string, root string) error {
			err := b.command(directory, b.compilerEnvironment(), "cmake", "-S", ".", "-B", "obj",
				"-DBUILD_SHARED_LIBS=OFF", "-Dcxx=OFF", "-Djpeg=OFF", "-Djbig=OFF", "-Dlerc=OFF",
				"-Dlzma=OFF", "-Dzstd=OFF", "-Dwebp=OFF", "-Dlibdeflate=OFF", "-Dzlib=ON",
				"-DZLIB_LIBRARY="+filepath.Join(b.sdk, "usr/lib/libz.tbd"), "-DZLIB_INCLUDE_DIR="+filepath.Join(b.sdk, "usr/include"))
			if err != nil {
				return err
			}
			return steps(
				execute("cmake", "--build", "obj", "--target", "tiff", "--parallel", b.jobs),
				compile("usr/bin/tiffutil",
					"-Iobj/libtiff", "-Iobj/port", "-Ilibtiff", "-Iport", `-DLOCAL_TIFFDUMP_PATH="tools/tiffdump.c"`,
					"-DTIFFUTIL_VERSION=350", "-fobjc-arc", "-Wl,-dead_strip", "tiffutil.m", "tiffdump_wrapper.c",
					"obj/libtiff/libtiff.a", "-lz", "-framework", "Foundation", "-framework", "CoreFoundation",
					"-framework", "CoreGraphics", "-framework", "ImageIO"),
			)(b, directory, root)
		},
		ship: []string{"usr/bin/tiffutil"},
	},
	{
		name:  "lsregister",
		build: compile(launchServicesPath+"Support/lsregister", "-std=gnu2x", "-fobjc-arc", "lsregister.m", "-framework", "CoreServices", "-framework", "Foundation"),
		ship:  []string{launchServicesPath + "Support/lsregister"},
	},
	{
		name: "xcselect",
		build: func(b *builder, directory string, root string) error {
			links := []string{"usr/bin/xcode-select"}
			for _, name := range developerTools {
				links = append(links, "usr/bin/"+name)
			}
			return steps(
				library("/usr/lib/libxcselect.dylib", append(ownSource, "-DXCSELECT_LIBRARY", "xcselect.c")...),
				compile("usr/bin/xcrun", append(ownSource, "xcselect.c")...),
				hardlinks("usr/bin/xcrun", links...),
			)(b, directory, root)
		},
		ship: []string{"usr/bin/*", "usr/lib/libxcselect.dylib"},
	},
	{
		name:   "7zip",
		source: gitSource("7zip-26.06", "https://github.com/ip7z/7zip.git", "26.06"),
		build: func(b *builder, directory string, root string) error {
			return steps(
				in("CPP/7zip/Bundles/Alone2", execute("make", "-f", "../../cmpl_mac_arm64.mak", "-j"+b.jobs,
					"O=output", "DISABLE_RAR=1", "USE_ASM=", "MY_ARCH="+strings.Join(b.cflags, " "), "CFLAGS_WARN_WALL=-Wall")),
				install("CPP/7zip/Bundles/Alone2/output/7zz", "usr/libexec/7zz", 0o755),
			)(b, directory, root)
		},
		ship: []string{"usr/libexec/7zz"},
	},
	{
		name: "storaged",
		build: func(b *builder, directory string, root string) error {
			frameworks := b.system("frameworks")
			return steps(
				compile("usr/libexec/storaged", slices.Concat(ownSource, []string{
					"-fobjc-arc", "-iquote", frameworks, "main.m", "images.m", "disk_archive.m", "components.m", "assets.m",
					"asset_archive.m", "transfer.m", filepath.Join(frameworks, "libsystem_swipterm.tbd"),
					"-lAppleArchive", "-framework", "Foundation", "-framework", "CoreFoundation", "-framework", "Security",
				})...),
				install("io.swipt.storaged.plist", "System/Library/LaunchDaemons/io.swipt.storaged.plist", 0o644),
			)(b, directory, root)
		},
		ship: []string{"usr/libexec/storaged", "System/Library/LaunchDaemons/io.swipt.storaged.plist"},
	},
	{
		// Apple publishes no source of launchctl; this one asks the launchd of the container.
		name: "launchctl",
		build: func(b *builder, directory string, root string) error {
			frameworks := b.system("frameworks")
			return compile("bin/launchctl", slices.Concat(ownSource, []string{
				"-fobjc-arc", "-iquote", frameworks, "launchctl.m", filepath.Join(frameworks, "libsystem_swipterm.tbd"),
				"-framework", "Foundation",
			})...)(b, directory, root)
		},
		ship: []string{"bin/launchctl"},
	},
	{
		name: "anisette",
		build: func(b *builder, directory string, root string) error {
			authKit := b.system("frameworks", "AuthKit")
			return compile("usr/libexec/swipterm-anisette", slices.Concat(ownSource, []string{
				"-fobjc-arc", "-iquote", authKit, "main.m", filepath.Join(authKit, "anisette.m"), "-framework", "Foundation",
			})...)(b, directory, root)
		},
		ship: []string{"usr/libexec/swipterm-anisette"},
	},
	{
		name:  "keychain",
		build: compile("usr/libexec/swipterm-keychain", slices.Concat(ownSource, []string{"-fobjc-arc", "main.m", "-framework", "Foundation", "-framework", "Security"})...),
		ship:  []string{"usr/libexec/swipterm-keychain"},
	},
	{
		name: "audio_cmds",
		build: func(b *builder, directory string, root string) error {
			audio := []string{"format.c", "-framework", "AudioToolbox", "-framework", "CoreFoundation"}
			return steps(
				compile("usr/bin/afconvert", slices.Concat(ownSource, []string{"afconvert.c"}, audio)...),
				compile("usr/bin/afinfo", slices.Concat(ownSource, []string{"afinfo.c"}, audio)...),
				compile("usr/bin/afplay", slices.Concat(ownSource, []string{"afplay.c"}, audio)...),
				compile("usr/bin/say", slices.Concat(ownSource, []string{"-fobjc-arc", "-Wno-deprecated-declarations", "say.m"}, audio, []string{
					"-framework", "Foundation", "-framework", "AppKit", "-framework", "AVFAudio", "-framework", "CoreAudio",
				})...),
			)(b, directory, root)
		},
		ship: []string{"usr/bin/*"},
	},
	ownCommand("sandbox-exec"),
	// Apple publishes no source of the current sw_vers; this one reads the system version as it does.
	ownCommand("sw_vers", "-framework", "CoreFoundation"),
	ownCommand("uuidgen"),
}

func compileArchiver(output string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		archive, err := b.installedPath("libarchive", "usr")
		if err != nil {
			return err
		}
		return compile(output, append(slices.Clone(arguments),
			"-I"+filepath.Join(archive, "include"), filepath.Join(archive, "lib/libarchive.a"),
			"-lexpat", "-llzma", "-lbz2", "-lz", "-liconv")...)(b, directory, root)
	}
}

func linkZshModules(b *builder, directory string, root string) error {
	path := filepath.Join(directory, "config.modules")
	content, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	lines := strings.Split(string(content), "\n")
	for index, line := range lines {
		if strings.HasPrefix(line, "name=zsh/db/gdbm ") || strings.HasPrefix(line, "name=zsh/pcre ") || !strings.Contains(line, " link=no ") {
			continue
		}
		line = strings.Replace(line, " link=no ", " link=static ", 1)
		_, modfile, _ := strings.Cut(line, " modfile=")
		modfile, _, _ = strings.Cut(modfile, " ")
		definition, err := os.ReadFile(filepath.Join(directory, modfile))
		if err != nil {
			return err
		}
		if slices.Contains(strings.Split(string(definition), "\n"), "load=yes") {
			line = strings.Replace(line, " load=no", " load=yes", 1)
		}
		lines[index] = line
	}
	return os.WriteFile(path, []byte(strings.Join(lines, "\n")), 0o644)
}

func linkNetworkHeaders(b *builder, directory string, root string) error {
	xnu, err := b.sourcePath(xnuSource)
	if err != nil {
		return err
	}
	include := filepath.Join(directory, "include")
	err = os.MkdirAll(filepath.Join(include, "sys"), 0o755)
	if err != nil {
		return err
	}
	for _, path := range []string{
		"net", "netinet", "netinet6", "netkey",
		"sys/event.h", "sys/event_private.h", "sys/kern_control.h", "sys/kern_control_private.h",
		"sys/kern_event.h", "sys/kern_event_private.h", "sys/mbuf.h", "sys/socket.h", "sys/socket_private.h",
		"sys/socketvar.h", "sys/sockio.h", "sys/sockio_private.h", "sys/sys_domain.h", "sys/sys_domain_private.h",
		"sys/unpcb.h", "sys/vsock_private.h",
	} {
		err = os.Symlink(filepath.Join(xnu, "bsd", path), filepath.Join(include, path))
		if err != nil {
			return err
		}
	}
	return nil
}
