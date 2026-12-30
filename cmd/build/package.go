package main

import (
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"slices"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

// A package is built in a copy of its source, over which the files of packages/<name> are laid and to
// which the patches among them are applied.
type pkg struct {
	name   string
	source source
	// Files of other sources that become part of the copy.
	grafts []graft
	build  recipe
	// The installed paths that go into the system, as path.Match patterns over the installed tree; a pattern ending in
	// "/" takes the directory with everything below it, and a pattern starting with "!" drops matches of the earlier
	// ones. Files under private/ are defaults of the data volume and go into its template.
	ship []string
}

type graft struct {
	source source
	path   string
	target string
}

var packages = slices.Concat(libraries, commands, unixCommands, missingCommands, security, frameworks)

func (b *builder) buildPackage(p pkg) error {
	directory := filepath.Join(b.work, "build", p.name)
	root := filepath.Join(b.work, "root", p.name)
	for _, path := range []string{directory, root} {
		err := os.RemoveAll(path)
		if err != nil {
			return err
		}
	}
	err := os.MkdirAll(root, 0o755)
	if err != nil {
		return err
	}
	if p.source.name == "" {
		err = os.MkdirAll(directory, 0o755)
	} else {
		err = b.graft(directory, graft{source: p.source})
	}
	for _, g := range p.grafts {
		if err == nil {
			err = b.graft(directory, g)
		}
	}
	if err != nil {
		return err
	}
	overlay := b.system("packages", p.name)
	_, err = os.Stat(overlay)
	if err == nil {
		err = tool.Run(exec.Command("cp", "-c", "-R", overlay+"/", directory))
		if err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	patch := filepath.Join(overlay, "port.patch")
	_, err = os.Stat(patch)
	if err == nil {
		err = b.command(directory, nil, "patch", "-p1", "-i", patch)
		if err != nil {
			return err
		}
	}
	return p.build(b, directory, root)
}

func (b *builder) graft(directory string, g graft) error {
	source, err := b.sourcePath(g.source)
	if err != nil {
		return err
	}
	target := filepath.Join(directory, g.target)
	err = os.MkdirAll(filepath.Dir(target), 0o755)
	if err != nil {
		return err
	}
	return tool.Run(exec.Command("cp", "-c", "-R", filepath.Join(source, g.path), target))
}

func (p pkg) ships(name string) bool {
	shipped := false
	for _, pattern := range p.ship {
		negated := strings.HasPrefix(pattern, "!")
		if shipPatternMatches(strings.TrimPrefix(pattern, "!"), name) {
			shipped = !negated
		}
	}
	return shipped
}

func shipPatternMatches(pattern string, name string) bool {
	if strings.HasSuffix(pattern, "/") {
		return strings.HasPrefix(name+"/", pattern)
	}
	matched, _ := path.Match(pattern, name)
	return matched
}

func (b *builder) sources() []source {
	sources := slices.Clone(headerSources)
	for _, p := range packages {
		if p.source.name != "" {
			sources = append(sources, p.source)
		}
		for _, g := range p.grafts {
			sources = append(sources, g.source)
		}
	}
	return sources
}

func (b *builder) installedPath(name string, elements ...string) (string, error) {
	path := filepath.Join(append([]string{b.work, "root", name}, elements...)...)
	_, err := os.Stat(path)
	if err != nil {
		return "", E.Cause(err, "package ", name, " is not built")
	}
	return path, nil
}
