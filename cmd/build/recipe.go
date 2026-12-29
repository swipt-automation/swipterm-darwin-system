package main

import (
	"os"
	"os/exec"
	osuser "os/user"
	"path/filepath"
	"slices"
	"strings"

	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

// A recipe builds the package in directory and installs it into root.
type recipe func(b *builder, directory string, root string) error

func steps(recipes ...recipe) recipe {
	return func(b *builder, directory string, root string) error {
		for _, r := range recipes {
			err := r(b, directory, root)
			if err != nil {
				return err
			}
		}
		return nil
	}
}

func execute(name string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return b.command(directory, nil, name, arguments...)
	}
}

// The internal SDK configuration that Apple's projects include.
const internalConfiguration = `#include "<DEVELOPER_DIR>/Makefiles/CoreOS/Xcode/BSD.xcconfig"`

func xcode(project string, targets []string, settings ...string) recipe {
	return func(b *builder, directory string, root string) error {
		var configurations []string
		for _, pattern := range []string{"*.xcconfig", "*/*.xcconfig"} {
			files, err := filepath.Glob(filepath.Join(directory, pattern))
			if err != nil {
				return err
			}
			configurations = append(configurations, files...)
		}
		for _, configuration := range configurations {
			content, err := os.ReadFile(configuration)
			if err != nil {
				return err
			}
			err = os.WriteFile(configuration, []byte(strings.ReplaceAll(string(content), internalConfiguration, "")), 0o644)
			if err != nil {
				return err
			}
		}
		arguments := []string{
			"install", "-quiet",
			"-project", project + ".xcodeproj",
			"-configuration", "Release",
			"-xcconfig", filepath.Join(b.work, "base.xcconfig"),
			"-parallelizeTargets", "-jobs", b.jobs, "-IDEBuildingContinueBuildingAfterErrors=YES",
			"DSTROOT=" + root,
			"OBJROOT=" + filepath.Join(directory, ".obj"),
			"SYMROOT=" + filepath.Join(directory, ".sym"),
		}
		for _, target := range targets {
			arguments = append(arguments, "-target", target)
		}
		return b.command(directory, nil, "xcodebuild", append(arguments, settings...)...)
	}
}

func (b *builder) writeXcodeConfiguration() error {
	content := strings.Join([]string{
		"SDKROOT = macosx",
		"ARCHS = arm64",
		"ONLY_ACTIVE_ARCH = NO",
		"COMPILATION_CACHE_ENABLE_CACHING = YES",
		"MACOSX_DEPLOYMENT_TARGET = " + deploymentTarget,
		"GCC_TREAT_WARNINGS_AS_ERRORS = NO",
		"CODE_SIGN_IDENTITY = -",
		"CODE_SIGN_ENTITLEMENTS =",
		"CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO",
		"DEBUG_INFORMATION_FORMAT = dwarf",
		"SUPPORTS_TEXT_BASED_API = NO",
		"INSTALL_OWNER = ",
		"INSTALL_GROUP = ",
		"SYSTEM_HEADER_SEARCH_PATHS = $(inherited) " + b.headers,
		"OTHER_CFLAGS = $(inherited) -mcpu=" + hostCPU + " -Wno-error -ffile-prefix-map=" + b.work + "=.",
		"",
	}, "\n")
	return os.WriteFile(filepath.Join(b.work, "base.xcconfig"), []byte(content), 0o644)
}

// projectScript runs a script phase that the project's omitted aggregate targets would run.
func projectScript(path string, environment ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return b.command(directory, append([]string{
			"DSTROOT=" + root, "SRCROOT=" + directory, "PROJECT_DIR=" + directory, "PLATFORM_NAME=macosx",
		}, environment...), "/bin/bash", "-e", path)
	}
}

func configure(arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return b.command(directory, b.compilerEnvironment(), "/bin/sh", append([]string{"./configure"}, arguments...)...)
	}
}

func makeTargets(targets ...string) recipe {
	return func(b *builder, directory string, root string) error {
		return b.command(directory, b.compilerEnvironment(), "make", append([]string{"-j" + b.jobs}, targets...)...)
	}
}

func makeInstall(b *builder, directory string, root string) error {
	return b.command(directory, b.compilerEnvironment(), "make", "-j"+b.jobs, "install", "DESTDIR="+root, "INSTALL_OWNER=")
}

func autotools(arguments ...string) recipe {
	return steps(configure(arguments...), makeTargets(), makeInstall)
}

func in(subdirectory string, r recipe) recipe {
	return func(b *builder, directory string, root string) error {
		return r(b, filepath.Join(directory, subdirectory), root)
	}
}

var ownSource = []string{"-std=c2x", "-Wall", "-Wextra", "-Werror"}

func compile(output string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		target := filepath.Join(root, output)
		err := os.MkdirAll(filepath.Dir(target), 0o755)
		if err != nil {
			return err
		}
		return b.command(directory, nil, b.cc, slices.Concat(b.cflags, []string{"-isystem", b.headers, "-o", target}, arguments)...)
	}
}

// library compiles a dynamic library with the versions macOS gives it.
func library(installName string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		versions, err := b.libraryVersions(installName)
		if err != nil {
			return err
		}
		return compile(installName, slices.Concat([]string{"-dynamiclib", "-install_name", installName}, versions, arguments)...)(b, directory, root)
	}
}

func xcodeCompilationCache() (string, error) {
	if cache := os.Getenv("LLVM_CACHE_CAS_PATH"); cache != "" {
		return cache, nil
	}
	content, _ := exec.Command("defaults", "read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation").Output()
	derivedData := strings.TrimSpace(string(content))
	if !filepath.IsAbs(derivedData) {
		current, err := osuser.Current()
		if err != nil {
			return "", err
		}
		derivedData = filepath.Join(current.HomeDir, "Library/Developer/Xcode/DerivedData")
	}
	return filepath.Join(derivedData, "CompilationCache.noindex", "builtin"), nil
}

func (b *builder) swiftc(directory string, output string, arguments ...string) error {
	err := os.MkdirAll(filepath.Dir(output), 0o755)
	if err != nil {
		return err
	}
	cache, err := xcodeCompilationCache()
	if err != nil {
		return err
	}
	return b.command(directory, nil, "xcrun", slices.Concat([]string{
		"--sdk", "macosx", "swiftc", "-target", "arm64-apple-macos" + deploymentTarget, "-target-cpu", hostCPU,
		"-O", "-whole-module-optimization", "-no-stdlib-rpath",
		"-explicit-module-build", "-cache-compile-job", "-cas-path", cache,
		// The coroutine frame allocator of Swift 6.2 is missing from the Swift runtimes of the supported hosts.
		"-Xfrontend", "-disable-emit-type-malloc-for-coro-frame",
		"-file-compilation-dir", ".", "-debug-prefix-map", directory + "=.", "-o", output,
	}, arguments)...)
}

func linkerArguments(arguments ...string) []string {
	var linker []string
	for _, argument := range arguments {
		linker = append(linker, "-Xlinker", argument)
	}
	return linker
}

func install(source string, target string, mode os.FileMode) recipe {
	return func(b *builder, directory string, root string) error {
		return tool.CopyFile(filepath.Join(directory, source), filepath.Join(root, target), mode)
	}
}

func hardlinks(source string, targets ...string) recipe {
	return func(b *builder, directory string, root string) error {
		for _, target := range targets {
			path := filepath.Join(root, target)
			err := os.MkdirAll(filepath.Dir(path), 0o755)
			if err != nil {
				return err
			}
			err = os.Remove(path)
			if err != nil && !os.IsNotExist(err) {
				return err
			}
			err = os.Link(filepath.Join(root, source), path)
			if err != nil {
				return err
			}
		}
		return nil
	}
}

func symlink(target string, path string) recipe {
	return func(b *builder, directory string, root string) error {
		return os.Symlink(target, filepath.Join(root, path))
	}
}
