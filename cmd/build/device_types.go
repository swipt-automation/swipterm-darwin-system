package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

const macOSCoreTypesBundle = "/System/Library/CoreServices/CoreTypes.bundle/Contents"

type utTypeDeclaration struct {
	Identifier       string         `json:"UTTypeIdentifier"`
	Description      string         `json:"UTTypeDescription"`
	ConformsTo       any            `json:"UTTypeConformsTo"`
	TagSpecification map[string]any `json:"UTTypeTagSpecification"`
}

type utBundlePlist struct {
	Exported []utTypeDeclaration `json:"UTExportedTypeDeclarations"`
}

type deviceModelEntry struct {
	model       string
	identifier  string
	description string
	baseType    string
}

var deviceModelBaseRoots = []string{
	"com.apple.iphone",
	"com.apple.ipad",
	"com.apple.ipod-touch",
	"com.apple.watch",
	"com.apple.apple-tv",
	"com.apple.homepod",
	"com.apple.visionpro",
	"com.apple.mac",
}

func loadDeviceModelEntries() ([]deviceModelEntry, error) {
	bundles := []string{macOSCoreTypesBundle}
	libraryDir := filepath.Join(macOSCoreTypesBundle, "Library")
	dirEntries, err := os.ReadDir(libraryDir)
	if err != nil {
		return nil, E.Cause(err, "read macOS CoreTypes Library")
	}
	for _, entry := range dirEntries {
		if strings.HasSuffix(entry.Name(), ".bundle") {
			bundles = append(bundles, filepath.Join(libraryDir, entry.Name(), "Contents"))
		}
	}
	slices.Sort(bundles[1:])

	parents := make(map[string][]string)
	type rawDecl struct {
		decl    utTypeDeclaration
		strings map[string]string
	}
	var allDecls []rawDecl

	for _, bundle := range bundles {
		infoPath := filepath.Join(bundle, "Info.plist")
		if _, err := os.Stat(infoPath); err != nil {
			continue
		}
		var plist utBundlePlist
		if err := readPlistJSON(infoPath, &plist); err != nil {
			return nil, E.Cause(err, "read ", infoPath)
		}
		var localized map[string]string
		stringsPath := filepath.Join(bundle, "Resources", "en.lproj", "InfoPlist.strings")
		if _, err := os.Stat(stringsPath); err == nil {
			_ = readPlistJSON(stringsPath, &localized)
		}
		for _, decl := range plist.Exported {
			if decl.Identifier == "" {
				continue
			}
			if conforms := stringSlice(decl.ConformsTo); len(conforms) > 0 {
				parents[decl.Identifier] = append(parents[decl.Identifier], conforms...)
			}
			allDecls = append(allDecls, rawDecl{decl: decl, strings: localized})
		}
	}

	resolveBase := func(identifier string) string {
		seen := make(map[string]struct{})
		queue := []string{identifier}
		for len(queue) > 0 {
			current := queue[0]
			queue = queue[1:]
			if _, ok := seen[current]; ok {
				continue
			}
			seen[current] = struct{}{}
			if slices.Contains(deviceModelBaseRoots, current) {
				return current
			}
			queue = append(queue, parents[current]...)
		}
		return "public.device"
	}

	byModel := make(map[string]deviceModelEntry)
	for _, item := range allDecls {
		codes := stringSlice(item.decl.TagSpecification["com.apple.device-model-code"])
		if len(codes) == 0 {
			continue
		}
		description := item.decl.Description
		if translated, ok := item.strings[description]; ok && translated != "" {
			description = translated
		}
		if description == "" {
			continue
		}
		baseType := resolveBase(item.decl.Identifier)
		for _, code := range codes {
			if code == "" {
				continue
			}
			existing, exists := byModel[code]
			if !exists || (existing.baseType == "public.device" && baseType != "public.device") {
				byModel[code] = deviceModelEntry{
					model:       code,
					identifier:  item.decl.Identifier,
					description: description,
					baseType:    baseType,
				}
			}
		}
	}
	if len(byModel) == 0 {
		return nil, E.New("no device-model-code declarations found in ", macOSCoreTypesBundle)
	}

	entries := make([]deviceModelEntry, 0, len(byModel))
	for _, entry := range byModel {
		entries = append(entries, entry)
	}
	slices.SortFunc(entries, func(a, b deviceModelEntry) int {
		return strings.Compare(a.model, b.model)
	})
	return entries, nil
}

func writeDeviceModelTypes(_ *builder, directory string) error {
	entries, err := loadDeviceModelEntries()
	if err != nil {
		return err
	}

	var out bytes.Buffer
	out.WriteString("static const struct swipterm_device_model kSwiptermDeviceModels[] = {\n")
	for _, entry := range entries {
		fmt.Fprintf(&out, "    {%s, %s, %s, %s},\n",
			strconv.Quote(entry.model),
			strconv.Quote(entry.identifier),
			strconv.Quote(entry.description),
			strconv.Quote(entry.baseType),
		)
	}
	out.WriteString("};\n")
	return os.WriteFile(filepath.Join(directory, "device_models.inc"), out.Bytes(), 0o644)
}

func readPlistJSON(path string, target any) error {
	output, err := tool.Output(exec.Command("/usr/bin/plutil", "-convert", "json", "-o", "-", path))
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(output), target)
}

func stringSlice(value any) []string {
	switch value := value.(type) {
	case string:
		if value == "" {
			return nil
		}
		return []string{value}
	case []any:
		result := make([]string, 0, len(value))
		for _, item := range value {
			if text, ok := item.(string); ok && text != "" {
				result = append(result, text)
			}
		}
		return result
	default:
		return nil
	}
}
