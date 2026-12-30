package main

import (
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

// A wrapper is a library of the system at the install name of a library of macOS, which guests load in place of the
// host's. It implements what the container has of its own (the file namespace, macOS interfaces the host library
// lacks) from the sources in frameworks/<name>, if there are any, and re-exports libraries of the host,
// named by "@host" and their install names, for everything else.
type wrapper struct {
	installName string
	// Whether it stands alone instead of re-exporting the host library of its install name.
	standalone bool
	// Whether it only forwards to another wrapper, which the sources of its name belong to.
	forwards bool
	// Further libraries that it re-exports.
	reexports []string
	// A host library that it re-exports only symbols of, by default those that macOS's library exports.
	from    string
	symbols []string
	// Classes of macOS that it has in place of the host's. The sources name them Swipterm instead of the class prefix,
	// which keeps the two apart in the Objective-C runtime.
	classes []string
	// Frameworks and libraries that its sources use.
	links []string
	// Whether its sources use libarchive, which it contains because the system has no library of it.
	archives bool
	// Runs before compiling sources to generate build-local inputs in directory.
	prepare func(b *builder, directory string) error
	// Compiler and linker arguments beyond those of every wrapper.
	cflags  []string
	ldflags []string
}

const hostPrefix = "@host"

func (w wrapper) name() string {
	return strings.TrimSuffix(path.Base(w.installName), ".dylib")
}

func (w wrapper) pkg() pkg {
	name := w.name()
	umbrella, _, nested := strings.Cut(w.installName, ".framework/Versions/A/Frameworks/")
	if nested {
		name = path.Base(umbrella) + "." + name
	}
	return pkg{
		name:  name,
		build: w.build,
		ship:  []string{strings.TrimPrefix(w.installName, "/")},
	}
}

func (w wrapper) build(b *builder, directory string, root string) error {
	sources := b.system("frameworks", w.name())
	var entries []os.DirEntry
	if !w.forwards {
		var err error
		entries, err = os.ReadDir(sources)
		if err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if len(entries) == 0 {
		sources = directory
	}
	if w.archives {
		archive, err := b.libarchive()
		if err != nil {
			return err
		}
		w.cflags = append(slices.Clone(w.cflags), "-I"+archive.headers)
		w.ldflags = slices.Concat(w.ldflags, []string{"-Wl,-load_hidden," + archive.library}, archive.links)
	}
	if w.prepare != nil {
		if err := w.prepare(b, directory); err != nil {
			return err
		}
		w.cflags = append(slices.Clone(w.cflags), "-I"+directory)
	}
	objects, err := w.compile(b, directory, sources, entries)
	if err != nil {
		return err
	}
	link, err := w.link(b, directory)
	if err != nil {
		return err
	}
	return library(w.installName, slices.Concat(objects, link, w.ldflags)...)(b, sources, root)
}

func (w wrapper) compile(b *builder, directory string, sources string, entries []os.DirEntry) ([]string, error) {
	var objects, swiftSources []string
	for _, entry := range entries {
		source := entry.Name()
		var language []string
		switch filepath.Ext(source) {
		case ".swift":
			swiftSources = append(swiftSources, source)
			continue
		case ".c":
		case ".m":
			language = []string{"-fobjc-arc"}
		default:
			continue
		}
		object := filepath.Join(directory, source+".o")
		err := b.command(sources, nil, b.cc, slices.Concat(b.cflags, []string{
			"-std=c2x", "-Wall", "-Wextra", "-Werror", "-fvisibility=hidden", "-iquote", b.system("frameworks"), "-c", source, "-o", object,
		}, language, w.cflags)...)
		if err != nil {
			return nil, err
		}
		objects = append(objects, object)
	}
	if len(swiftSources) == 0 {
		return objects, nil
	}
	// Import the SDK module under its real name, but emit its ABI for the guest.
	// Use the wrapper's explicit host reexports instead of autolinking the SDK.
	object := filepath.Join(directory, "swift.o")
	return append(objects, object), b.swiftc(sources, object, append([]string{
		"-parse-as-library", "-emit-object", "-module-name", "Guest" + w.name(), "-module-abi-name", w.name(),
		"-Xfrontend", "-disable-all-autolinking", "-Xfrontend", "-disable-force-load-symbols",
	}, swiftSources...)...)
}

// link returns the linker arguments for what the wrapper re-exports and uses. The linker takes a symbol from the first
// library that has it.
func (w wrapper) link(b *builder, directory string) ([]string, error) {
	// Install names under /usr/lib and /System/Library would otherwise make the linker hold the library to the rules
	// of the dyld shared cache, which "@host" names break.
	link := []string{"-Wl,-not_for_dyld_shared_cache", "-Wl,-dead_strip_dylibs"}
	if w.from != "" {
		symbols, err := w.reexportSymbols(b, directory)
		if err != nil {
			return nil, err
		}
		link = append(link, symbols...)
	}
	reexports := slices.Clone(w.reexports)
	if !w.standalone {
		reexports = slices.Insert(reexports, 0, hostPrefix+w.installName)
	}
	for _, installName := range reexports {
		stub := stubPath(b.sdk, installName)
		host, found := strings.CutPrefix(installName, hostPrefix)
		if found {
			var err error
			stub, err = b.writeHostStub(directory, host)
			if err != nil {
				return nil, err
			}
		}
		link = append(link, "-Wl,-reexport_library,"+stub)
	}
	for _, name := range w.classes {
		for _, symbol := range []string{"_OBJC_CLASS_$_", "_OBJC_METACLASS_$_"} {
			link = append(link, "-Wl,-alias,"+symbol+"Swipterm"+name[2:]+","+symbol+name)
		}
	}
	link = append(link, b.system("frameworks", "libsystem_swipterm.tbd"))
	for _, name := range w.links {
		library, isLibrary := strings.CutPrefix(name, "lib")
		if isLibrary {
			link = append(link, "-l"+library)
		} else {
			link = append(link, "-framework", name)
		}
	}
	return append(link, "-lobjc"), nil
}

// reexportSymbols returns the linker arguments that re-export symbols of w.from. Hosts that lack some of them still
// load the library.
func (w wrapper) reexportSymbols(b *builder, directory string) ([]string, error) {
	symbols := w.symbols
	if len(symbols) == 0 {
		exports, err := macOSExports(w.installName)
		if err != nil {
			return nil, err
		}
		for name := range exports {
			symbols = append(symbols, name)
		}
		slices.Sort(symbols)
	}
	stub := filepath.Join(directory, "symbols.tbd")
	err := os.WriteFile(stub, []byte("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\ninstall-name: '"+hostPrefix+w.from+
		"'\nexports:\n  - targets: [ arm64-macos ]\n    symbols: [ "+strings.Join(symbols, ", ")+" ]\n...\n"), 0o644)
	if err != nil {
		return nil, err
	}
	list := filepath.Join(directory, "symbols.exp")
	return []string{"-Wl,-weak_library," + stub, "-Wl,-reexported_symbols_list," + list},
		os.WriteFile(list, []byte(strings.Join(symbols, "\n")+"\n"), 0o644)
}
