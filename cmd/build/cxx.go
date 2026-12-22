package main

import (
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"golang.org/x/sync/errgroup"
)

// The sources of the shared library in libcxx/src/CMakeLists.txt, with threads, the random device, localization and
// the filesystem library enabled.
var libcxxSources = []string{
	"algorithm.cpp", "any.cpp", "bind.cpp", "call_once.cpp", "charconv.cpp", "chrono.cpp", "error_category.cpp",
	"exception.cpp", "expected.cpp", "filesystem/filesystem_clock.cpp", "filesystem/filesystem_error.cpp",
	"filesystem/path.cpp", "functional.cpp", "hash.cpp", "memory.cpp", "memory_resource.cpp",
	"new_handler.cpp", "new_helpers.cpp", "optional.cpp", "print.cpp", "random_shuffle.cpp", "ryu/d2fixed.cpp", "ryu/d2s.cpp",
	"ryu/f2s.cpp", "stdexcept.cpp", "string.cpp", "system_error.cpp", "typeinfo.cpp", "valarray.cpp", "variant.cpp",
	"vector.cpp", "verbose_abort.cpp",
	"atomic.cpp", "barrier.cpp", "condition_variable_destructor.cpp", "condition_variable.cpp", "future.cpp",
	"mutex_destructor.cpp", "mutex.cpp", "shared_mutex.cpp", "thread.cpp",
	"random.cpp",
	"fstream.cpp", "ios.cpp", "ios.instantiations.cpp", "iostream.cpp", "locale.cpp", "ostream.cpp", "regex.cpp",
	"strstream.cpp",
	"filesystem/directory_entry.cpp", "filesystem/directory_iterator.cpp", "filesystem/operations.cpp",
}

var libcxx = pkg{
	name: "libc++",
	source: gitSource("llvm-project-22.1.6", "https://github.com/llvm/llvm-project.git", "llvmorg-22.1.6",
		"libcxx/include", "libcxx/lib", "libcxx/src", "libcxxabi/include", "libc/shared", "libc/hdr",
		"libc/include/llvm-libc-macros", "libc/include/llvm-libc-types", "libc/src/__support"),
	build: func(b *builder, directory string, root string) error {
		const installName = "/usr/lib/libc++.1.dylib"
		flags := slices.Concat(b.cflags, []string{
			// The site configuration and the assertion handler are those of the SDK's libc++.
			"-std=c++23", "-nostdinc++", "-Ilibcxx/include", "-idirafter", filepath.Join(b.sdk, "usr/include/c++/v1"),
			"-Ilibcxxabi/include", "-Ilibcxx/src", "-Ilibc",
			"-DLIBC_NAMESPACE=__llvm_libc_common_utils", "-fvisibility=hidden", "-fvisibility-inlines-hidden",
			"-fsized-deallocation", "-D_LIBCPP_BUILDING_LIBRARY", "-D_LIBCPP_AVAILABILITY_MINIMUM_HEADER_VERSION=2",
			"-D_LIBCPP_REMOVE_TRANSITIVE_INCLUDES", "-DLIBCXX_BUILDING_LIBCXXABI", "-c",
		})
		inputs := []string{"hardening.cc", "typed_new.cc"}
		for _, name := range libcxxSources {
			inputs = append(inputs, "libcxx/src/"+name)
		}
		var objects []string
		var group errgroup.Group
		group.SetLimit(runtime.NumCPU())
		for _, input := range inputs {
			object := strings.TrimSuffix(input, filepath.Ext(input)) + ".o"
			objects = append(objects, object)
			group.Go(func() error {
				return b.command(directory, nil, b.cc+"++", append(slices.Clone(flags), input, "-o", object)...)
			})
		}
		err := group.Wait()
		if err != nil {
			return err
		}
		abi, err := b.writeHostStub(directory, "/usr/lib/libc++abi.dylib")
		if err != nil {
			return err
		}
		return library(installName, append(objects,
			"-nostdlib++", "-Wl,-not_for_dyld_shared_cache", "-Wl,-reexport_library,"+abi,
			"-Wl,-force_symbols_not_weak_list,libcxx/lib/notweak.exp", "-Wl,-force_symbols_weak_list,libcxx/lib/weak.exp",
		)...)(b, directory, root)
	},
	ship: []string{"usr/lib/libc++.1.dylib"},
}
