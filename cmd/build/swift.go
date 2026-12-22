package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
)

var swiftDarwin = pkg{
	name: "libswiftDarwin",
	source: gitSource("swift-5.9-RELEASE", "https://github.com/apple/swift.git", "swift-5.9-RELEASE",
		"stdlib/public/Platform", "utils/gyb.py", "utils/availability-macros.def"),
	build: func(b *builder, directory string, root string) error {
		platform := filepath.Join(directory, "stdlib", "public", "Platform")
		sources := []string{"Platform.swift", "TiocConstants.swift", "POSIXError.swift", "MachError.swift"}
		for _, name := range []string{"Darwin.swift", "tgmath.swift"} {
			err := b.command(platform, nil, "python3", "../../../utils/gyb.py", "--line-directive", "", "-o", name, name+".gyb")
			if err != nil {
				return err
			}
			sources = append(sources, name)
		}
		macros, err := os.ReadFile(filepath.Join(directory, "utils", "availability-macros.def"))
		if err != nil {
			return err
		}
		arguments := []string{
			"-Xfrontend", "-disable-force-load-symbols",
			"-module-name", "Darwin", "-module-link-name", "swiftDarwin", "-Xfrontend", "-autolink-force-load",
			"-enable-library-evolution", "-Xfrontend", "-disable-objc-attr-requires-foundation-module",
			"-D", "SWIFT_ENABLE_REFLECTION", "-D", "SWIFT_STDLIB_HAS_ENVIRON", "-Xcc", "-DSWIFT_STDLIB_HAS_ENVIRON",
		}
		// The SDK splits the Darwin overlay into libraries that older hosts lack; this library is all of them.
		for _, name := range []string{"swift_Builtin_float", "swift_DarwinFoundation1", "swift_DarwinFoundation2", "swift_DarwinFoundation3"} {
			arguments = append(arguments, "-Xfrontend", "-disable-autolink-library", "-Xfrontend", name)
		}
		for line := range strings.Lines(string(macros)) {
			line = strings.TrimSpace(line)
			if line != "" && !strings.HasPrefix(line, "#") {
				arguments = append(arguments, "-Xfrontend", "-define-availability", "-Xfrontend", line)
			}
		}
		return in("stdlib/public/Platform", swiftLibrary("/usr/lib/swift/libswiftDarwin.dylib", append(arguments, sources...)...))(b, directory, root)
	},
	ship: []string{"usr/lib/swift/libswiftDarwin.dylib"},
}

// The availability of System releases in the Darwin ABI, as swift-system's Package.swift declares it.
var swiftSystemAvailability = []string{
	"0.0.1:macOS 11.0, iOS 14.0, watchOS 7.0, tvOS 14.0",
	"0.0.2:macOS 12.0, iOS 15.0, watchOS 8.0, tvOS 15.0",
	"0.0.3:macOS 12.3, iOS 15.4, watchOS 8.5, tvOS 15.4",
	"1.1.0:macOS 12.3, iOS 15.4, watchOS 8.5, tvOS 15.4",
	"1.1.1:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4",
	"1.2.0:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4",
	"1.2.1:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4",
	"1.3.0:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4",
	"1.3.1:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4, visionOS 1.0",
	"1.3.2:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4, visionOS 1.0",
	"1.4.0:macOS 14.4, iOS 17.4, watchOS 10.4, tvOS 17.4, visionOS 1.0",
	"1.7.0:macOS 27.0, iOS 27.0, watchOS 27.0, tvOS 27.0, visionOS 27.0",
	"1.9.0:macOS 9999, iOS 9999, watchOS 9999, tvOS 9999, visionOS 9999",
	"199:macOS 9999, iOS 9999, watchOS 9999, tvOS 9999, visionOS 9999",
}

var swiftSystem = pkg{
	name:   "libswiftSystem",
	source: gitSource("swift-system-1.9.1", "https://github.com/apple/swift-system.git", "1.9.1"),
	build: in("Sources", func(b *builder, directory string, root string) error {
		err := b.command(directory, nil, b.cc, append(slices.Clone(b.cflags), "-fvisibility=hidden", "-ICSystem/include", "-c", "CSystem/shims.c", "-o", "shims.o")...)
		if err != nil {
			return err
		}
		arguments := []string{
			"-module-name", "System", "-module-link-name", "swiftSystem", "-Xfrontend", "-autolink-force-load",
			"-swift-version", "6", "-enable-library-evolution",
			"-D", "SYSTEM_PACKAGE_DARWIN", "-D", "SYSTEM_ABI_STABLE", "-enable-experimental-feature", "Lifetimes",
			"-I", "CSystem/include", "shims.o",
		}
		for _, availability := range swiftSystemAvailability {
			arguments = append(arguments, "-enable-experimental-feature", "AvailabilityMacro=System "+availability)
		}
		for _, pattern := range []string{"*.swift", "FilePath/*.swift", "FileSystem/*.swift", "Internals/*.swift"} {
			sources, err := filepath.Glob(filepath.Join(directory, "System", pattern))
			if err != nil {
				return err
			}
			arguments = append(arguments, sources...)
		}
		return swiftLibrary("/usr/lib/swift/libswiftSystem.dylib", arguments...)(b, directory, root)
	}),
	ship: []string{"usr/lib/swift/libswiftSystem.dylib"},
}

const argumentParserInstallName = "/System/Library/PrivateFrameworks/ArgumentParserInternal.framework/Versions/A/ArgumentParserInternal"

// macOS ships swift-argument-parser as a private framework, which the iOS cache lacks. ArgumentParserToolInfo is part
// of the same module there.
var argumentParser = pkg{
	name:   "ArgumentParserInternal",
	source: gitSource("swift-argument-parser-1.5.1", "https://github.com/apple/swift-argument-parser.git", "1.5.1"),
	build: in("Sources", func(b *builder, directory string, root string) error {
		arguments := []string{
			"-module-name", "ArgumentParserInternal", "-swift-version", "5", "-enable-library-evolution", "-suppress-warnings",
		}
		for _, pattern := range []string{"ArgumentParser/*.swift", "ArgumentParser/*/*.swift", "ArgumentParserToolInfo/*.swift"} {
			sources, err := filepath.Glob(filepath.Join(directory, pattern))
			if err != nil {
				return err
			}
			arguments = append(arguments, sources...)
		}
		return swiftLibrary(argumentParserInstallName, arguments...)(b, directory, root)
	}),
	ship: []string{strings.TrimPrefix(argumentParserInstallName, "/")},
}

func swiftLibrary(installName string, arguments ...string) recipe {
	return func(b *builder, directory string, root string) error {
		versions, err := b.libraryVersions(installName)
		if err != nil {
			return err
		}
		return b.swiftc(directory, filepath.Join(root, installName), slices.Concat(
			[]string{"-parse-as-library", "-emit-library"}, linkerArguments(append([]string{"-install_name", installName}, versions...)...), arguments)...)
	}
}
