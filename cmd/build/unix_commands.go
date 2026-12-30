package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var manSource = gitSource("freebsd-src-13.2.0-man", "https://github.com/freebsd/freebsd-src.git", "release/13.2.0", "usr.bin/man", "contrib/mandoc")

// The other commands of macOS that scripts and terminals use.
var unixCommands = []pkg{
	{
		name:   "vim",
		source: appleSource("vim-167"),
		build: xcode("vim", []string{"all"}, "ALTERNATE_OWNER="+strconv.Itoa(os.Getuid()),
			"ALTERNATE_GROUP="+strconv.Itoa(os.Getgid()), "ALTERNATE_MODE=u+rwX,go+rX"),
		ship: []string{"usr/bin/*", "usr/share/vim/"},
	},
	{
		name:   "nano",
		source: gitSource("alpine-2.26", "https://repo.or.cz/alpine.git", "v2.26"),
		build:  buildPico,
		ship:   []string{"usr/bin/*"},
	},
	{
		name:   "screen",
		source: appleSource("screen-29"),
		build:  xcode("screen", []string{"screen"}, "GCC_PREPROCESSOR_DEFINITIONS="),
		ship:   []string{"usr/bin/screen", "usr/share/screen/"},
	},
	{
		name:   "man",
		source: manSource,
		build:  buildMan,
		ship:   []string{"usr/bin/*", "usr/share/man/man5/man.conf.5"},
	},
	{
		name:   "doc_cmds",
		source: appleSource("doc_cmds-69"),
		build:  xcode("doc_cmds", []string{"makewhatis"}),
		ship:   []string{"usr/libexec/makewhatis*"},
	},
	{
		name:   "bc",
		source: appleSource("bc-35"),
		build:  steps(xcode("bc", []string{"bc"}), hardlinks("usr/bin/bc", "usr/bin/dc")),
		ship:   []string{"usr/bin/bc", "usr/bin/dc"},
	},
	{
		name:   "sqlite3",
		source: gitSource("sqlite-3.54.0", "https://github.com/sqlite/sqlite.git", "version-3.54.0"),
		build: steps(
			// UPDATE and DELETE with LIMIT require a parser generated with this option.
			configure("--disable-tcl", "--update-limit"),
			makeTargets("sqlite3.c", "shell.c"),
			compile("usr/bin/sqlite3", "-DHAVE_EDITLINE", "-DHAVE_ISNAN", "-DSQLITE_BUG_COMPATIBLE_20160819", "-DSQLITE_DQS=3",
				"-DSQLITE_ENABLE_LOCKING_STYLE=1", "-DSQLITE_MAX_MMAP_SIZE=1073741824", "-DSQLITE_STMTJRNL_SPILL=131072",
				"-DSQLITE_DEFAULT_LOOKASIDE=1200,102", "-DSQLITE_HAVE_ZLIB", "-DSQLITE_WITHOUT_ZONEMALLOC", "-DSQLITE_OMIT_LOAD_EXTENSION",
				"-DSQLITE_THREADSAFE=2", "-DSQLITE_USE_URI=1", "-DSQLITE_DEFAULT_AUTOVACUUM=1", "-DSQLITE_DEFAULT_CACHE_SIZE=2000",
				"-DSQLITE_DEFAULT_CKPTFULLFSYNC=1", "-DSQLITE_DEFAULT_JOURNAL_SIZE_LIMIT=32768", "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
				"-DSQLITE_DEFAULT_MEMSTATUS=0", "-DSQLITE_OMIT_AUTORESET", "-DSQLITE_MAX_FUNCTION_ARG=127",
				"-DSQLITE_MAX_VARIABLE_NUMBER=500000", "-DSQLITE_MAX_LENGTH=2147483645", "-DSQLITE_MAX_PAGE_COUNT=1073741823",
				"-DSQLITE_ENABLE_API_ARMOR", "-DSQLITE_ENABLE_BYTECODE_VTAB", "-DSQLITE_ENABLE_CARRAY",
				"-DSQLITE_ENABLE_COLUMN_METADATA", "-DSQLITE_ENABLE_DBPAGE_VTAB", "-DSQLITE_ENABLE_DBSTAT_VTAB",
				"-DSQLITE_ENABLE_EXPLAIN_COMMENTS", "-DSQLITE_ENABLE_FTS3", "-DSQLITE_ENABLE_FTS3_PARENTHESIS",
				"-DSQLITE_ENABLE_FTS3_TOKENIZER", "-DSQLITE_ENABLE_FTS4", "-DSQLITE_ENABLE_FTS5",
				"-DSQLITE_ENABLE_MATH_FUNCTIONS", "-DSQLITE_ENABLE_NORMALIZE", "-DSQLITE_ENABLE_PERCENTILE",
				"-DSQLITE_ENABLE_PREUPDATE_HOOK", "-DSQLITE_ENABLE_RTREE", "-DSQLITE_ENABLE_SESSION", "-DSQLITE_ENABLE_SETLK_TIMEOUT",
				"-DSQLITE_ENABLE_SNAPSHOT", "-DSQLITE_ENABLE_STMT_SCANSTATUS", "-DSQLITE_ENABLE_UNKNOWN_SQL_FUNCTION",
				"-DSQLITE_ENABLE_UPDATE_DELETE_LIMIT", "shell.c", "sqlite3.c", "-ledit", "-lz"),
			install("sqlite3.1", "usr/share/man/man1/sqlite3.1", 0o644),
		),
		ship: []string{"usr/bin/sqlite3"},
	},
	{
		name:   "netcat",
		source: appleSource("netcat-56"),
		build: steps(
			linkNetworkHeaders,
			xcode("netcat", []string{"nc"},
				"HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)/include",
				"OTHER_CFLAGS=$(inherited) -DPRIVATE -DALIGNBYTES=_ALIGNBYTES -DALIGN=_ALIGN",
				"OTHER_LDFLAGS=$(inherited) -Wl,-dead_strip_dylibs"),
		),
		ship: []string{"usr/bin/nc"},
	},
	{
		name:   "bind9",
		source: appleSource("bind9-65"),
		build: in("bind9", func(b *builder, directory string, root string) error {
			return steps(
				configure("--prefix=/usr", "--sysconfdir=/private/etc", "--localstatedir=/private/var",
					"--enable-atomic=no", "--with-openssl=no", "--without-gssapi", "--enable-symtable=none", "--with-libxml2=no",
					"CFLAGS="+strings.Join(b.cflags, " ")+" -std=gnu89", "LDFLAGS="+strings.Join(b.cflags, " ")+" -lresolv"),
				makeTargets("-C", "lib"),
				execute("make", "-C", "bin/dig", "install", "DESTDIR="+root),
				execute("make", "-C", "bin/nsupdate", "install", "DESTDIR="+root),
			)(b, directory, root)
		}),
		ship: []string{"usr/bin/dig", "usr/bin/host", "usr/bin/nslookup", "usr/bin/nsupdate"},
	},
	{
		name:   "lsof",
		source: appleSource("lsof-76"),
		grafts: []graft{{xnuSource, "bsd/sys/vsock_private.h", "lsof/include/sys/vsock_private.h"}},
		build: in("lsof", func(b *builder, directory string, root string) error {
			err := b.command(directory, []string{"LSOF_INCLUDE=" + filepath.Join(b.sdk, "usr/include"), "LSOF_VSTR=21.0"},
				"sh", "Configure", "-n", "darwin")
			if err != nil {
				return err
			}
			return steps(
				execute("sed", "-i", "", "s/ dchannel.o dnexus.o//", "Makefile"),
				makeTargets("version.h"),
				// The version names the user and the machine that built it.
				execute("sed", "-i", "", `/LSOF_VERSION/! { /LSOF_CINFO/!s/".*"/""/; }`, "version.h"),
				makeTargets("-o", "version.h", "CFGF=-DHASIPv6 -DHASUTMPX -DHAS_STRFTIME -DDARWINV=2100",
					"CFGL=-L./lib -llsof", "DINC=-I"+filepath.Join(directory, "include"),
					"DEBUG="+strings.Join(b.cflags, " ")+" -fdepscan=off -Wno-deprecated-non-prototype"),
				install("lsof", "usr/sbin/lsof", 0o755),
				install("lsof.8", "usr/share/man/man8/lsof.8", 0o644),
			)(b, directory, root)
		}),
		ship: []string{"usr/sbin/lsof"},
	},
	{
		name:   "tcsh",
		source: appleSource("tcsh-75"),
		build: steps(
			in("tcsh", autotools("--prefix=/usr", "--bindir=/bin", "--mandir=/usr/share/man", "--disable-nls",
				"ac_cv_func_sbrk=no", `CPPFLAGS=-D_PATH_TCSHELL='"/bin/tcsh"' -DDARWIN`)),
			hardlinks("bin/tcsh", "bin/csh"),
			install("csh.cshrc", "private/etc/csh.cshrc", 0o644),
			install("csh.login", "private/etc/csh.login", 0o644),
			install("csh.logout", "private/etc/csh.logout", 0o644),
		),
		ship: []string{"bin/tcsh", "bin/csh", "private/etc/csh.*"},
	},
	{
		name:   "tidy",
		source: appleSource("tidy-20.1"),
		build:  xcode("tidy", []string{"libtidy-static", "libtidy", "tidy", "tab2space"}),
		ship:   []string{"usr/bin/*", "usr/lib/libtidy*"},
	},
	{
		name:   "cron",
		source: appleSource("cron-52"),
		build: steps(
			xcode("cron", []string{"cron", "crontab"}, "ENABLE_USER_SCRIPT_SANDBOXING=NO"),
			install("com.vix.cron.plist", "System/Library/LaunchDaemons/com.vix.cron.plist", 0o644),
		),
		ship: []string{"usr/bin/crontab", "usr/sbin/cron", "System/Library/LaunchDaemons/com.vix.cron.plist", "private/var/at/"},
	},
	{
		name:   "notifyutil",
		source: appleSource("Libnotify-348.120.4"),
		build: steps(
			compile("usr/bin/notifyutil", "-I.", "notifyutil/notifyutil.c"),
			install("notifyutil/notifyutil.1", "usr/share/man/man1/notifyutil.1", 0o644),
		),
		ship: []string{"usr/bin/notifyutil"},
	},
	{
		name:   "dns-sd",
		source: appleSource("mDNSResponder-2881.120.11"),
		build: steps(
			compile("usr/bin/dns-sd", "-ImDNSShared", "-IClients", "Clients/dns-sd.c", "Clients/ClientCommon.c"),
			install("mDNSShared/dns-sd.1", "usr/share/man/man1/dns-sd.1", 0o644),
		),
		ship: []string{"usr/bin/dns-sd"},
	},
	{
		name:   "top",
		source: appleSource("top-144"),
		grafts: []graft{
			{xnuSource, "bsd/sys/kern_memorystatus.h", "sys/kern_memorystatus.h"},
			{xnuSource, "bsd/sys/reason.h", "sys/reason.h"},
		},
		build: steps(
			// The project does not know that top links libtop.
			xcode("top", []string{"libtop"}, "HEADER_SEARCH_PATHS=$(inherited) $(SRCROOT)", "OTHER_CFLAGS=$(inherited) -DPRIVATE"),
			xcode("top", []string{"top"}),
		),
		ship: []string{"usr/bin/top"},
	},
	{
		name:   "mail_cmds",
		source: appleSource("mail_cmds-43"),
		build:  xcode("mail_cmds", []string{"mail", "mailx"}),
		ship:   []string{"usr/bin/mail", "usr/bin/mailx"},
	},
	{
		name:   "pl",
		source: forkSource("foundation_cmds"),
		build:  compile("usr/bin/pl", "-fobjc-arc", "pl/pl.m", "-framework", "Foundation"),
		ship:   []string{"usr/bin/pl"},
	},
	{
		name:   "remote_cmds",
		source: appleSource("remote_cmds-308"),
		build:  xcode("remote_cmds", []string{"tftp", "wall"}),
		ship:   []string{"usr/bin/tftp", "usr/bin/wall"},
	},
	{
		name:   "at",
		source: appleSource("system_cmds-1042.120.1"),
		build: steps(
			xcode("system_cmds", []string{"at", "atrun"}),
			hardlinks("usr/bin/at", "usr/bin/atq", "usr/bin/atrm", "usr/bin/batch"),
			install("atrun/com.apple.atrun.plist", "System/Library/LaunchDaemons/com.apple.atrun.plist", 0o644),
			func(b *builder, directory string, root string) error {
				return b.command(root, nil, "mkdir", "-p", "private/var/at/jobs")
			},
		),
		ship: []string{
			"usr/bin/at", "usr/bin/atq", "usr/bin/atrm", "usr/bin/batch", "usr/libexec/atrun", "usr/lib/cron",
			"System/Library/LaunchDaemons/com.apple.atrun.plist", "private/var/at/",
		},
	},
}

func buildPico(b *builder, directory string, root string) error {
	return steps(
		// The scan for the compilation cache does not find the headers that its sources include from ".".
		configure("CFLAGS="+strings.Join(b.cflags, " ")+" -fdepscan=off", "--prefix=/usr", "--disable-nls", "--disable-dependency-tracking",
			"--without-ssl", "--without-ldap", "--without-krb5", "--without-smime", "--without-tcl",
			"alpine_os_credential_cache=no", "ac_cv_func_qsort_argtype=void"),
		makeTargets("-j1", "c-client.d", "c-client", "BINARIES=utf8.o"),
		in("pith", makeTargets("helptext.h")),
		in("pith/osdep", makeTargets()),
		in("pith/charconv", makeTargets()),
		in("pico/osdep", makeTargets()),
		in("pico", makeTargets("pico", "LIBS=-lncurses")),
		install("pico/pico", "usr/bin/pico", 0o755),
		install("doc/man1/pico.1", "usr/share/man/man1/pico.1", 0o644),
		symlink("pico", "usr/bin/nano"),
		symlink("pico.1", "usr/share/man/man1/nano.1"),
	)(b, directory, root)
}

func buildMan(b *builder, directory string, root string) error {
	mandoc := filepath.Join(directory, "contrib/mandoc")
	config := "PREFIX=/usr\nOSNAME=macOS\nCFLAGS='" + strings.Join(b.cflags, " ") + "'\n"
	err := os.WriteFile(filepath.Join(mandoc, "configure.local"), []byte(config), 0o644)
	if err != nil {
		return err
	}
	return steps(
		in("contrib/mandoc", steps(
			execute("sed", "-i", "", `s/"FreeBSD /"/`, "msec.in"),
			configure(), makeTargets("mandoc", "demandoc", "soelim"),
			install("mandoc", "usr/bin/mandoc", 0o755),
			install("mandoc.1", "usr/share/man/man1/mandoc.1", 0o644),
			install("demandoc", "usr/bin/demandoc", 0o755),
			install("demandoc.1", "usr/share/man/man1/demandoc.1", 0o644),
			install("soelim", "usr/bin/mandoc_soelim", 0o755),
			install("soelim.1", "usr/share/man/man1/mandoc_soelim.1", 0o644),
		)),
		symlink("mandoc_soelim", "usr/bin/soelim"),
		in("usr.bin/man", steps(
			install("man.sh", "usr/bin/man", 0o755),
			install("man.1", "usr/share/man/man1/man.1", 0o644),
			install("manpath.1", "usr/share/man/man1/manpath.1", 0o644),
			install("man.conf.5", "usr/share/man/man5/man.conf.5", 0o644),
		)),
		hardlinks("usr/bin/man", "usr/bin/manpath", "usr/bin/whatis", "usr/bin/apropos"),
	)(b, directory, root)
}
