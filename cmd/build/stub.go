package main

import (
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

var (
	stubInstallName = regexp.MustCompile(`(?m)^install-name:\s*'([^']*)'`)
	stubVersion     = regexp.MustCompile(`(?m)^(current|compatibility)-version:\s*([0-9.]+)`)
	libraryVersion  = regexp.MustCompile(`(?s)cmd: LC_ID_DYLIB\n.*?cur-vers: ([0-9.]+)\n\s*compat-vers: ([0-9.]+)`)
)

func stubPath(sdk string, installName string) string {
	return filepath.Join(sdk, strings.TrimSuffix(installName, ".dylib")+".tbd")
}

// libraryVersions returns the linker arguments for the versions that guests link a library against.
func (b *builder) libraryVersions(installName string) ([]string, error) {
	content, err := os.ReadFile(stubPath(b.sdk, installName))
	if os.IsNotExist(err) {
		// The SDK has no stub of the libraries that Apple keeps for itself.
		output, err := tool.Output(exec.Command("xcrun", "dyld_info", "-load_commands", installName))
		if err != nil {
			return nil, err
		}
		version := libraryVersion.FindStringSubmatch(output)
		if version == nil {
			return nil, E.New("missing versions of ", installName)
		}
		return []string{"-current_version", version[1], "-compatibility_version", version[2]}, nil
	}
	if err != nil {
		return nil, err
	}
	// The first document of a stub declares the library, and the others those it re-exports.
	document, _, _ := strings.Cut(string(content), "\n--- !tapi-tbd")
	versions := map[string]string{"current": "1", "compatibility": "1"}
	for _, version := range stubVersion.FindAllStringSubmatch(document, -1) {
		versions[version[1]] = version[2]
	}
	return []string{"-current_version", versions["current"], "-compatibility_version", versions["compatibility"]}, nil
}

// writeHostStub writes the SDK's stub of a library under its "@host" name into directory and returns its path.
func (b *builder) writeHostStub(directory string, installName string) (string, error) {
	content, err := os.ReadFile(stubPath(b.sdk, installName))
	if err != nil {
		return "", err
	}
	path := filepath.Join(directory, "host", filepath.Base(stubPath("", installName)))
	err = os.MkdirAll(filepath.Dir(path), 0o755)
	if err != nil {
		return "", err
	}
	return path, os.WriteFile(path, stubInstallName.ReplaceAll(content, []byte("install-name: '@host$1'")), 0o644)
}

// writeExports writes the list of symbols that macOS's own build of a library exports into directory and returns its
// path.
func (b *builder) writeExports(directory string, name string, installName string, omit ...string) (string, error) {
	exports, err := macOSExports(installName)
	if err != nil {
		return "", err
	}
	for _, symbol := range omit {
		delete(exports, symbol)
	}
	path := filepath.Join(directory, name)
	return path, os.WriteFile(path, []byte(strings.Join(slices.Sorted(maps.Keys(exports)), "\n")+"\n"), 0o644)
}

func macOSExports(installName string) (map[string]bool, error) {
	output, err := tool.Output(exec.Command("xcrun", "dyld_info", "-exports", installName))
	if err != nil {
		return nil, err
	}
	exports := make(map[string]bool)
	for line := range strings.Lines(output) {
		fields := strings.Fields(line)
		if len(fields) >= 2 && (strings.HasPrefix(fields[0], "0x") || fields[0] == "[re-export]") {
			exports[fields[1]] = true
		}
	}
	return exports, nil
}
