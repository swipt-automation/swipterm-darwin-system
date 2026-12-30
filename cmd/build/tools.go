package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

var toolGroups = []struct {
	name, formula, order, commands string
}{
	{"clang", "llvm", "XCODE_FIRST", "clang clang++ clangd cc=clang c++=clang++ llvm-gcc=clang llvm-g++=clang++ gcc=clang g++=clang++"},
	{"git", "git", "BREW_FIRST", "git git-receive-pack git-shell git-upload-archive git-upload-pack"},
	{"python", "python", "BREW_FIRST", "python3 pip3"},
	{"swift", "swift", "XCODE_FIRST", "swift swiftc"},
	{"ruby", "ruby@3.4", "BREW_ONLY", "ruby gem irb erb ri rdoc bundle bundler rake"},
	{"perl", "perl", "BREW_ONLY", "perl perl5.34=perl corelist cpan enc2xs encguess h2ph h2xs instmodsh json_pp perlbug perldoc perlivp piconv pl2pm pod2html pod2man pod2text pod2usage podchecker prove ptar ptardiff ptargrep shasum splain streamzip xsubpp zipdetails"},
	{"file", "file-formula", "BREW_ONLY", "file"},
	{"ssh", "openssh", "BREW_ONLY", "ssh scp sftp ssh-add ssh-agent ssh-copy-id ssh-keygen ssh-keyscan"},
}

func buildToolSelector(b *builder, directory, root string) error {
	var groups strings.Builder
	var links []string
	for _, group := range toolGroups {
		fmt.Fprintf(&groups, "{%q, %q, %s, (const command[]){", group.name, group.formula, group.order)
		for entry := range strings.FieldsSeq(group.commands) {
			name, target, alias := strings.Cut(entry, "=")
			if !alias {
				target = name
			}
			fmt.Fprintf(&groups, "{%q, %q},", name, target)
			links = append(links, "usr/bin/"+name)
		}
		groups.WriteString("{}}},\n")
	}
	err := os.WriteFile(filepath.Join(directory, "groups.inc"), []byte(groups.String()), 0o644)
	if err != nil {
		return err
	}
	const selector = "usr/libexec/tool-select"
	return steps(
		compile(selector, append(ownSource, "tools.c", "request.c", "-lxcselect")...),
		hardlinks(selector, links...),
	)(b, directory, root)
}
