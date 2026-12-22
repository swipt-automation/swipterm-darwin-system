package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

var localeToolsSource = gitSource("adv_cmds-locale-216.100.1", "https://github.com/apple-oss-distributions/adv_cmds.git",
	"adv_cmds-216.100.1", "mklocale", "colldef")

var locale = pkg{
	// iOS 15-17 libsystem_c accepts only RuneMagA LC_CTYPE and 1.1A LC_COLLATE; iOS 18+ supports both.
	name: "locale",
	source: gitSource("freebsd-locale-10.4.0", "https://github.com/freebsd/freebsd-src.git", "release/10.4.0",
		"share/mklocale", "share/colldef", "share/timedef", "share/monetdef", "share/numericdef", "share/msgdef"),
	grafts: []graft{{localeToolsSource, "", "tools"}},
	build: steps(
		in("tools/mklocale", compileLocaleTool("mklocale", "yacc.y", "lex.l")),
		in("tools/colldef", compileLocaleTool("colldef", "parse.y", "scan.l", "-Ilocale")),
		localeCategory("mklocale", "LC_CTYPE", func(b *builder, directory string, source string, output string) error {
			return b.command(directory, nil, "tools/mklocale/mklocale", "-o", output, source)
		}),
		localeCategory("colldef", "LC_COLLATE", func(b *builder, directory string, source string, output string) error {
			return b.command(directory, nil, "tools/colldef/colldef", "-I", "share/colldef", "-o", output, source)
		}),
		localeCategory("timedef", "LC_TIME", stripLocaleComments),
		localeCategory("monetdef", "LC_MONETARY", stripLocaleComments),
		localeCategory("numericdef", "LC_NUMERIC", stripLocaleComments),
		localeCategory("msgdef", "LC_MESSAGES/LC_MESSAGES", stripLocaleComments),
		installUTF8Locales,
	),
	ship: []string{"usr/share/locale/"},
}

const localePath = "usr/share/locale"

func compileLocaleTool(name string, parser string, scanner string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return steps(
			execute("yacc", "-d", parser),
			execute("lex", "-o", "lex.yy.c", scanner),
			execute(b.cc, append([]string{"-O2", "-Wno-error", "-D__FBSDID(id)=", "-I.", "-isystem", b.headers, "y.tab.c", "lex.yy.c", "-ll", "-o", name}, arguments...)...),
		)(b, directory, root)
	}
}

type localeCompiler func(b *builder, directory string, source string, output string) error

func localeCategory(name string, category string, compile localeCompiler) recipe {
	return func(b *builder, directory string, root string) error {
		sources := filepath.Join("share", name)
		variable, err := parseLocaleMakefile(filepath.Join(directory, sources, "Makefile"))
		if err != nil {
			return err
		}
		for _, locale := range variable("LOCALES") {
			output := filepath.Join(root, localePath, locale, category)
			err = os.MkdirAll(filepath.Dir(output), 0o755)
			if err == nil {
				err = compile(b, directory, filepath.Join(sources, locale+".src"), output)
			}
			if err != nil {
				return E.Cause(err, category, " of ", locale)
			}
		}
		encodings := variable("ENCODINGS")
		for _, encoding := range encodings {
			for _, aliasEncoding := range encodings {
				for _, pair := range variable(encoding + "_" + aliasEncoding) {
					// "name" stands for "name:name", and ":name" for the locale that is named as its encoding.
					name, alias, renamed := strings.Cut(pair, ":")
					target := encoding
					if name != "" {
						target = name + "." + encoding
					}
					if !renamed {
						alias = name
					}
					err = linkLocaleCategory(root, target, alias+"."+aliasEncoding, category)
					if err != nil {
						return err
					}
				}
			}
		}
		return nil
	}
}

func stripLocaleComments(b *builder, directory string, source string, output string) error {
	content, err := os.ReadFile(filepath.Join(directory, source))
	if err != nil {
		return err
	}
	lines := common.Filter(bytes.SplitAfter(content, []byte("\n")), func(line []byte) bool {
		return !bytes.HasPrefix(line, []byte("#"))
	})
	return os.WriteFile(output, bytes.Join(lines, nil), 0o644)
}

func linkLocaleCategory(root string, target string, locale string, category string) error {
	link := filepath.Join(root, localePath, locale, category)
	err := os.MkdirAll(filepath.Dir(link), 0o755)
	if err != nil {
		return err
	}
	err = os.Remove(link)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	relative, err := filepath.Rel(filepath.Dir(link), filepath.Join(root, localePath, target, category))
	if err != nil {
		return err
	}
	return os.Symlink(relative, link)
}

// installUTF8Locales adds the locale C.UTF-8 and the names of the UTF-8 locales without their encoding.
func installUTF8Locales(b *builder, directory string, root string) error {
	locales := filepath.Join(root, localePath)
	names, err := filepath.Glob(filepath.Join(locales, "*.UTF-8"))
	if err != nil {
		return err
	}
	for _, name := range names {
		alias := strings.TrimSuffix(name, ".UTF-8")
		_, err = os.Lstat(alias)
		if err == nil {
			continue
		}
		err = os.Symlink(filepath.Base(name), alias)
		if err != nil {
			return err
		}
	}
	err = b.command(directory, nil, "cp", "-R", "C.UTF-8", locales)
	if err == nil {
		err = linkLocaleCategory(root, "UTF-8", "C.UTF-8", "LC_CTYPE")
	}
	if err == nil {
		err = linkLocaleCategory(root, "la_LN.US-ASCII", "C.UTF-8", "LC_COLLATE")
	}
	return err
}

// parseLocaleMakefile returns the variables of a locale category's makefile, expanded.
func parseLocaleMakefile(path string) (func(string) []string, error) {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	variables := make(map[string][]string)
	for line := range strings.Lines(strings.ReplaceAll(string(content), "\\\n", " ")) {
		name, value, assigned := strings.Cut(line, "=")
		if assigned && !strings.HasPrefix(name, "#") && !strings.HasPrefix(name, "\t") {
			variables[strings.TrimSpace(name)] = strings.Fields(value)
		}
	}
	var expand func(name string) []string
	expand = func(name string) []string {
		var values []string
		for _, value := range variables[name] {
			reference, found := strings.CutPrefix(value, "${")
			reference = strings.TrimSuffix(reference, "}")
			// The only modifier they use prefixes every word.
			reference, prefix, _ := strings.Cut(reference, ":C/^/")
			if !found {
				values = append(values, value)
			} else {
				values = append(values, common.Map(expand(reference), func(item string) string { return strings.TrimSuffix(prefix, "/") + item })...)
			}
		}
		return values
	}
	return expand, nil
}
