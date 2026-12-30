package main

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"text/template"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"

	"golang.org/x/sync/errgroup"
)

const (
	frameworkName   = "LibSwiptermDarwinSystem"
	imageFilename   = "darwin-system.apfs"
	iosVersion      = "15.0"
	macOSVersion    = "14.0"
	xcframeworkPath = "Frameworks/" + frameworkName + ".xcframework"
	archivePath     = "build/" + frameworkName + ".xcframework.zip"
)

type frameworkPlatform struct {
	sdk               string
	target            string
	slice             string
	bundlePlatform    string
	minimumVersionKey string
	minimumVersion    string
	versioned         bool
	includeImage      bool
}

var frameworkPlatforms = []frameworkPlatform{
	{
		sdk:               "macosx",
		target:            "arm64-apple-macos" + macOSVersion,
		slice:             "macos-arm64",
		bundlePlatform:    "MacOSX",
		minimumVersionKey: "LSMinimumSystemVersion",
		minimumVersion:    macOSVersion,
		versioned:         true,
		includeImage:      true,
	},
	{
		sdk:               "iphoneos",
		target:            "arm64-apple-ios" + iosVersion,
		slice:             "ios-arm64",
		bundlePlatform:    "iPhoneOS",
		minimumVersionKey: "MinimumOSVersion",
		minimumVersion:    iosVersion,
		includeImage:      true,
	},
	{
		sdk:               "iphonesimulator",
		target:            "arm64-apple-ios" + iosVersion + "-simulator",
		slice:             "ios-arm64-simulator",
		bundlePlatform:    "iPhoneSimulator",
		minimumVersionKey: "MinimumOSVersion",
		minimumVersion:    iosVersion,
	},
}

var frameworkInfoPlist = template.Must(template.New("Info.plist").Parse(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>{{.Name}}</string>
	<key>CFBundleIdentifier</key>
	<string>io.swipt.{{.Name}}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>{{.Name}}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>{{.Platform}}</string>
	</array>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>{{.MinimumVersionKey}}</key>
	<string>{{.MinimumVersion}}</string>
</dict>
</plist>
`))

const (
	frameworkHeader = "#pragma once\n\nconst char *swipterm_darwin_system_digest(void);\nconst char *swipterm_darwin_system_device_marketing_name(const char *model);\n"
	moduleMap       = "framework module " + frameworkName + " {\n    header \"" + frameworkName + ".h\"\n    export *\n}\n"
)

func (b *builder) writeXCFramework(imagePath string, digest string, archive bool) error {
	stage := filepath.Join("build", "frameworks")
	err := os.RemoveAll(stage)
	if err != nil {
		return err
	}
	err = os.MkdirAll(stage, 0o755)
	if err != nil {
		return err
	}
	entries, err := loadDeviceModelEntries()
	if err != nil {
		return err
	}
	var source bytes.Buffer
	source.WriteString("#include <stddef.h>\n#include <stdlib.h>\n#include <string.h>\n\n")
	fmt.Fprintf(&source, "const char *swipterm_darwin_system_digest(void) {\n    return %s;\n}\n\n", strconv.Quote(digest))
	source.WriteString("struct swipterm_device_marketing_name {\n    const char *model;\n    const char *name;\n};\n\n")
	source.WriteString("static const struct swipterm_device_marketing_name kSwiptermDeviceMarketingNames[] = {\n")
	for _, entry := range entries {
		fmt.Fprintf(&source, "    {%s, %s},\n", strconv.Quote(entry.model), strconv.Quote(entry.description))
	}
	source.WriteString(`};

static int compare_device_marketing_name(const void *key, const void *element) {
    const struct swipterm_device_marketing_name *entry = element;
    return strcmp((const char *)key, entry->model);
}

const char *swipterm_darwin_system_device_marketing_name(const char *model) {
    if (!model || !model[0]) {
        return NULL;
    }
    const struct swipterm_device_marketing_name *entry = bsearch(
        model,
        kSwiptermDeviceMarketingNames,
        sizeof(kSwiptermDeviceMarketingNames) / sizeof(kSwiptermDeviceMarketingNames[0]),
        sizeof(kSwiptermDeviceMarketingNames[0]),
        compare_device_marketing_name);
    return entry ? entry->name : NULL;
}
`)
	sourcePath := filepath.Join(stage, "system.c")
	err = os.WriteFile(sourcePath, source.Bytes(), 0o644)
	if err != nil {
		return err
	}

	clang, err := tool.Output(exec.Command("xcrun", "--find", "clang"))
	if err != nil {
		return err
	}
	libtool, err := tool.Output(exec.Command("xcrun", "--find", "libtool"))
	if err != nil {
		return err
	}

	frameworks := make([]string, len(frameworkPlatforms))
	var group errgroup.Group
	for index, platform := range frameworkPlatforms {
		group.Go(func() error {
			framework, err := b.buildFrameworkSlice(clang, libtool, stage, sourcePath, imagePath, platform)
			if err != nil {
				return E.Cause(err, "build framework slice ", platform.slice)
			}
			frameworks[index] = framework
			return nil
		})
	}
	err = group.Wait()
	if err != nil {
		return err
	}

	err = os.RemoveAll(xcframeworkPath)
	if err != nil {
		return err
	}
	err = os.MkdirAll(filepath.Dir(xcframeworkPath), 0o755)
	if err != nil {
		return err
	}
	args := []string{"-create-xcframework"}
	for _, framework := range frameworks {
		args = append(args, "-framework", framework)
	}
	args = append(args, "-output", xcframeworkPath)
	err = tool.Run(exec.Command("xcodebuild", args...))
	if err != nil {
		return err
	}
	if !archive {
		return nil
	}
	err = os.RemoveAll(archivePath)
	if err != nil {
		return err
	}
	return tool.Run(exec.Command("ditto", "-c", "-k", "--norsrc", "--noextattr", "--keepParent", xcframeworkPath, archivePath))
}

func (b *builder) buildFrameworkSlice(clang string, libtool string, stage string, sourcePath string, imagePath string, platform frameworkPlatform) (string, error) {
	sdkPath, err := tool.Output(exec.Command("xcrun", "--sdk", platform.sdk, "--show-sdk-path"))
	if err != nil {
		return "", err
	}
	sliceDir := filepath.Join(stage, platform.slice)
	framework, err := filepath.Abs(filepath.Join(sliceDir, frameworkName+".framework"))
	if err != nil {
		return "", err
	}
	contents := framework
	resources := framework
	if platform.versioned {
		contents = filepath.Join(framework, "Versions", "A")
		resources = filepath.Join(contents, "Resources")
	}
	for _, dir := range []string{resources, filepath.Join(contents, "Headers"), filepath.Join(contents, "Modules")} {
		err = os.MkdirAll(dir, 0o755)
		if err != nil {
			return "", err
		}
	}

	objectPath := filepath.Join(sliceDir, "system.o")
	err = tool.Run(exec.Command(clang, "-target", platform.target, "-isysroot", sdkPath, "-O2", "-fno-common",
		"-ffile-prefix-map="+b.repository+"=.", "-c", sourcePath, "-o", objectPath))
	if err != nil {
		return "", err
	}
	libCmd := exec.Command(libtool, "-static", "-no_warning_for_no_symbols", "-o", filepath.Join(contents, frameworkName), objectPath)
	libCmd.Env = append(os.Environ(), "ZERO_AR_DATE=1")
	err = tool.Run(libCmd)
	if err != nil {
		return "", err
	}

	err = os.WriteFile(filepath.Join(contents, "Headers", frameworkName+".h"), []byte(frameworkHeader), 0o644)
	if err != nil {
		return "", err
	}
	err = os.WriteFile(filepath.Join(contents, "Modules", "module.modulemap"), []byte(moduleMap), 0o644)
	if err != nil {
		return "", err
	}

	var plist bytes.Buffer
	err = frameworkInfoPlist.Execute(&plist, map[string]string{
		"Name":              frameworkName,
		"Platform":          platform.bundlePlatform,
		"MinimumVersionKey": platform.minimumVersionKey,
		"MinimumVersion":    platform.minimumVersion,
	})
	if err != nil {
		return "", err
	}
	err = os.WriteFile(filepath.Join(resources, "Info.plist"), plist.Bytes(), 0o644)
	if err != nil {
		return "", err
	}

	if platform.includeImage {
		destination := filepath.Join(resources, imageFilename)
		if exec.Command("cp", "-c", imagePath, destination).Run() != nil {
			err = tool.CopyFile(imagePath, destination, 0o644)
			if err != nil {
				return "", err
			}
		} else {
			err = os.Chmod(destination, 0o644)
			if err != nil {
				return "", err
			}
		}
	}

	if platform.versioned {
		err = os.Symlink("A", filepath.Join(framework, "Versions", "Current"))
		if err != nil {
			return "", err
		}
		for _, name := range []string{frameworkName, "Headers", "Modules", "Resources"} {
			err = os.Symlink(filepath.Join("Versions", "Current", name), filepath.Join(framework, name))
			if err != nil {
				return "", err
			}
		}
	}
	return framework, nil
}
