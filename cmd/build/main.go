package main

import (
	"flag"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"

	"golang.org/x/sync/errgroup"
)

const (
	// The oldest macOS release a supported host maps to: iOS 15 runs the system as macOS 12.
	deploymentTarget = "12.0"
	// Without it, clang and swiftc target the M1 for macOS and use instructions that older iPhones lack.
	hostCPU = "apple-a7"
)

type builder struct {
	repository string
	work       string
	sdk        string
	hostSDK    string
	cc         string
	jobs       string
	epoch      int64
	headers    string
	deps       string
	env        []string
	cflags     []string
}

func main() {
	fetch := flag.String("fetch", "", "Fetch sources into the specified work directory and exit")
	pack := flag.Bool("pack", false, "Package already-built packages without rebuilding")
	image := flag.String("image", "", "Write only the raw APFS base system image to the specified path")
	archive := flag.Bool("archive", false, "Write the release zip archive of the XCFramework")
	flag.Parse()
	var err error
	if *fetch != "" {
		err = (&builder{work: *fetch}).fetchSources()
	} else {
		err = run(flag.Args(), *pack, *image, *archive)
	}
	if err != nil {
		log.Fatal(err)
	}
}

func run(names []string, pack bool, image string, archive bool) error {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		return E.New("darwin system builds on darwin/arm64")
	}
	for _, name := range names {
		if !slices.ContainsFunc(packages, func(p pkg) bool { return p.name == name }) {
			return E.New("unknown package ", name)
		}
	}
	b, err := newBuilder()
	if err != nil {
		return err
	}
	if !pack {
		err = b.fetchSources()
		if err != nil {
			return err
		}
		if len(names) == 0 {
			for _, name := range []string{"build", "root", "deps"} {
				err = os.RemoveAll(filepath.Join(b.work, name))
				if err != nil {
					return err
				}
			}
		}
		err = b.installHeaders()
		if err != nil {
			return err
		}
		// Libraries build with earlier ones, and everything else only with libraries.
		for _, stage := range []struct {
			packages    []pkg
			concurrency int
		}{{libraries, 1}, {slices.Concat(commands, unixCommands, missingCommands, security, frameworks), 4}} {
			var group errgroup.Group
			group.SetLimit(stage.concurrency)
			for _, p := range stage.packages {
				if len(names) > 0 && !slices.Contains(names, p.name) {
					continue
				}
				group.Go(func() error {
					os.Stderr.WriteString("build " + p.name + "\n")
					err := b.buildPackage(p)
					if err != nil {
						return E.Cause(err, "build ", p.name)
					}
					return nil
				})
			}
			err = group.Wait()
			if err != nil {
				return err
			}
		}
	}
	return b.writeSystem(image, archive)
}

func newBuilder() (*builder, error) {
	repository, err := os.Getwd()
	if err != nil {
		return nil, err
	}
	cache, err := os.UserCacheDir()
	if err != nil {
		return nil, err
	}
	work := filepath.Join(cache, "swipterm-darwin-system")
	err = os.MkdirAll(work, 0o755)
	if err != nil {
		return nil, err
	}
	// The sandbox Xcode runs script phases in only allows resolved paths.
	work, err = filepath.EvalSymlinks(work)
	if err != nil {
		return nil, err
	}
	b := &builder{
		repository: repository,
		work:       work,
		jobs:       strconv.Itoa(runtime.NumCPU()),
		headers:    filepath.Join(work, "include"),
		deps:       filepath.Join(work, "deps"),
	}
	var developer string
	for _, query := range []struct {
		result  *string
		command []string
	}{
		{&b.sdk, []string{"xcrun", "--sdk", "macosx", "--show-sdk-path"}},
		{&b.hostSDK, []string{"xcrun", "--sdk", "iphoneos", "--show-sdk-path"}},
		{&b.cc, []string{"xcrun", "--sdk", "macosx", "-f", "clang"}},
		{&developer, []string{"xcode-select", "-p"}},
	} {
		*query.result, err = tool.Output(exec.Command(query.command[0], query.command[1:]...))
		if err != nil {
			return nil, err
		}
	}
	b.epoch, _ = strconv.ParseInt(os.Getenv("SOURCE_DATE_EPOCH"), 10, 64)
	b.cflags = []string{
		"-arch", "arm64", "-mcpu=" + hostCPU, "-isysroot", b.sdk, "-mmacosx-version-min=" + deploymentTarget,
		"-Os", "-ffile-prefix-map=" + work + "=.",
		"-fdepscan=inline",
	}
	home, _ := os.UserHomeDir()
	b.env = []string{
		"PATH=/usr/bin:/bin:/usr/sbin:/sbin",
		"HOME=" + home,
		"TMPDIR=" + os.TempDir(),
		"LANG=C",
		"DEVELOPER_DIR=" + developer,
		"SDKROOT=" + b.sdk,
		"MACOSX_DEPLOYMENT_TARGET=" + deploymentTarget,
		"ZERO_AR_DATE=1",
		"SOURCE_DATE_EPOCH=" + strconv.FormatInt(b.epoch, 10),
		"PKG_CONFIG_LIBDIR=" + filepath.Join(b.deps, "lib", "pkgconfig"),
	}
	for _, key := range []string{"CLANG_MODULE_CACHE_PATH", "LLVM_CACHE_CAS_PATH"} {
		if value := os.Getenv(key); value != "" {
			b.env = append(b.env, key+"="+value)
		}
	}
	return b, nil
}

func (b *builder) system(elements ...string) string {
	return filepath.Join(append([]string{b.repository}, elements...)...)
}

func (b *builder) command(directory string, environment []string, name string, arguments ...string) error {
	command := exec.Command(name, arguments...)
	command.Dir = directory
	command.Env = append(slices.Clone(b.env), environment...)
	return tool.Run(command)
}

func (b *builder) compilerEnvironment() []string {
	flags := strings.Join(b.cflags, " ")
	return []string{
		"CC=" + b.cc,
		"CXX=" + b.cc + "++",
		"CFLAGS=" + flags,
		"CXXFLAGS=" + flags,
		"CPPFLAGS=-I" + filepath.Join(b.deps, "include") + " -isystem " + b.headers,
		"LDFLAGS=" + flags + " -L" + filepath.Join(b.deps, "lib"),
	}
}
