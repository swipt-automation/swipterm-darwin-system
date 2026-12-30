package main

import (
	"archive/tar"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
)

// The system is laid out like the macOS system volume and every container shows it read-only: its root entries make
// the root directory of a container, the data volume of a container is mounted at System/Volumes/Data and shows its
// directories at each firmlink, and System/Library/Templates/Data holds what a new data volume starts with.
const (
	templateRoot  = "System/Library/Templates/Data"
	dataVolume    = "System/Volumes/Data"
	firmlinksPath = "usr/share/firmlinks"
	classesPath   = "usr/share/objc-classes"
	uiSoundsPath  = "System/Library/Audio/UISounds"
)

// The guest paths backed by the data volume, each by the data volume directory of the same name.
var firmlinks = []string{
	"Applications", "Library", "System/Library/AssetsV2", "System/Library/Caches",
	"System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "Users", "Volumes", "cores", "opt", "private",
	"usr/local",
}

var systemDirectories = []string{
	"System/Library/CoreServices", uiSoundsPath, dataVolume, "bin", "dev", "sbin",
	"usr/bin", "usr/lib", "usr/libexec", "usr/sbin", "usr/share",
}

// Files that the runtime mounts its own over.
var systemMountPoints = []string{
	"System/Library/CoreServices/SystemVersion.plist",
	"System/Library/CoreServices/SystemVersionCompat.plist",
}

var privateAliases = []string{"etc", "tmp", "var"}

func systemSymlinks() map[string]string {
	links := map[string]string{
		// macOS has a program here that executes the selected shell, which takes as long as another process.
		"bin/sh":                "/private/var/select/sh",
		"private/var/select/sh": "/bin/bash",
		"usr/bin/open":          "/usr/local/bin/open",
		"usr/bin/pbcopy":        "/usr/local/bin/pbcopy",
		"usr/bin/pbpaste":       "/usr/local/bin/pbpaste",
		"System/Applications/Swipterm Browser.app/Contents/MacOS/open": "/usr/local/bin/open",
		"System/Library/CoreServices/.SystemVersionPlatform.plist":     "SystemVersion.plist",
	}
	for _, name := range privateAliases {
		links[name] = "/private/" + name
	}
	for name, sound := range alertSounds {
		links["System/Library/Sounds/"+name+".aiff"] = "/" + uiSoundsPath + "/" + sound + ".caf"
	}
	// Xcode's optional system components live on the writable data volume.
	for _, name := range []string{
		"System/Library/PrivateFrameworks/AirTrafficHost.framework",
		"System/Library/PrivateFrameworks/CryptexKitHost.framework",
		"System/Library/PrivateFrameworks/DeviceLink.framework",
		"System/Library/PrivateFrameworks/Mercury.framework",
		"System/Library/PrivateFrameworks/MobileDevice.framework",
		"System/Library/PrivateFrameworks/RemotePairing.framework",
		"usr/bin/rvictl", "usr/libexec/rpmuxd",
	} {
		links[name] = "/Library/Apple/" + name
	}
	return links
}

// The alert sounds of macOS, each by the nearest among the sounds of iOS, which the runtime mounts at uiSoundsPath.
var alertSounds = map[string]string{
	"Basso":     "payment_failure",
	"Blow":      "SentMessage",
	"Bottle":    "navigation_pop",
	"Frog":      "PINSubmit_AX",
	"Funk":      "ReceivedMessage",
	"Glass":     "ussd",
	"Hero":      "multiway_invitation",
	"Morse":     "PINEnterDigit_AX",
	"Ping":      "warsaw",
	"Pop":       "PINDelete_AX",
	"Purr":      "PINDelete",
	"Sosumi":    "health_notification",
	"Submarine": "shake",
	"Tink":      "Tink",
}

// Directories of the data volume template beyond the firmlinks and the parents of its files.
var templateDirectories = []string{
	"Library/Application Support", "Library/Caches", "Library/Keychains", "Library/LaunchAgents",
	"Library/LaunchDaemons", "Library/Preferences", "Users/Shared", "private/etc/paths.d", "private/etc/sudoers.d",
	"private/tmp", "private/var/at/tabs", "private/var/at/tmp", "private/var/db", "private/var/db/lockdown", "private/var/empty", "private/var/folders",
	"private/var/log", "private/var/root", "private/var/run", "private/var/tmp",
}

type attributes struct {
	uid  int
	gid  int
	mode int64
}

// Owners and permissions that differ from root:wheel and the installed permissions.
var attributeOverrides = map[string]attributes{
	"usr/bin/su":                                 {0, 0, 0o4755},
	"usr/bin/at":                                 {0, 0, 0o4555},
	"usr/bin/crontab":                            {0, 0, 0o4755},
	"usr/bin/top":                                {0, 0, 0o4555},
	"usr/bin/chfn":                               {0, 0, 0o4755},
	"usr/bin/passwd":                             {0, 0, 0o4755},
	"usr/bin/sudo":                               {0, 0, 0o4755},
	templateRoot + "/Applications":               {0, 80, 0o775},
	templateRoot + "/Users":                      {0, 80, 0o755},
	templateRoot + "/Users/Shared":               {0, 0, 0o1777},
	templateRoot + "/private/etc/sudoers":        {0, 0, 0o440},
	templateRoot + "/private/tmp":                {0, 0, 0o1777},
	templateRoot + "/private/var/at":             {1, 0, 0o755},
	templateRoot + "/private/var/at/jobs":        {1, 0, 0o755},
	templateRoot + "/private/var/at/spool":       {1, 0, 0o755},
	templateRoot + "/private/var/at/tabs":        {0, 0, 0o700},
	templateRoot + "/private/var/at/tmp":         {0, 0, 0o700},
	templateRoot + "/private/var/db/dslocal":     {0, 0, 0o700},
	templateRoot + "/private/var/db/lockdown":    {213, 213, 0o701},
	templateRoot + "/private/var/empty":          {0, 3, 0o755},
	templateRoot + "/private/var/root":           {0, 0, 0o750},
	templateRoot + "/private/var/run":            {0, 1, 0o775},
	templateRoot + "/private/var/tmp":            {0, 0, 0o1777},
	templateRoot + "/" + dslocalPath:             {0, 0, 0o700},
	templateRoot + "/" + path.Dir(dslocalPath):   {0, 0, 0o700},
	templateRoot + "/" + dslocalPath + "/groups": {0, 0, 0o700},
	templateRoot + "/" + dslocalPath + "/users":  {0, 0, 0o700},
}

// An entry is a node of the system. The names of a hard-linked file share one.
type entry struct {
	header tar.Header
	// The file that holds its content, or the content.
	source string
	data   []byte
}

type system struct {
	entries map[string]*entry
	files   map[[2]uint64]*entry
}

func (b *builder) writeSystem(imagePath string, archive bool) error {
	s := &system{entries: make(map[string]*entry), files: make(map[[2]uint64]*entry)}
	for _, name := range slices.Concat(systemDirectories, firmlinks) {
		err := s.directory(name)
		if err != nil {
			return err
		}
	}
	for _, name := range slices.Concat(firmlinks, templateDirectories) {
		err := s.directory(templateRoot + "/" + name)
		if err != nil {
			return err
		}
	}
	files := accountFiles()
	for _, name := range systemMountPoints {
		files[name] = nil
	}
	files[firmlinksPath] = []byte("/" + dataVolume + "\t\n" + strings.Join(common.Map(firmlinks, func(name string) string { return "/" + name + "\t" + name + "\n" }), ""))
	classes, err := b.classTable()
	if err != nil {
		return err
	}
	files[classesPath] = classes
	for name, data := range files {
		mode := int64(0o644)
		if strings.HasPrefix(name, dslocalPath) {
			mode = 0o600
		}
		err = s.file(systemPath(name), mode, data)
		if err != nil {
			return err
		}
	}
	for name, target := range systemSymlinks() {
		err = s.symlink(systemPath(name), target)
		if err != nil {
			return err
		}
	}
	err = s.addTree(pkg{ship: []string{"Library/", "System/", "private/"}}, b.system("root"))
	if err != nil {
		return err
	}
	for _, p := range packages {
		root, err := b.installedPath(p.name)
		if err != nil {
			return err
		}
		err = s.addTree(p, root)
		if err != nil {
			return E.Cause(err, "collect ", p.name)
		}
	}
	err = s.linkFrameworks()
	if err != nil {
		return err
	}
	for name, override := range attributeOverrides {
		e := s.entries[name]
		if e == nil {
			return E.New("attributes for missing path ", name)
		}
		e.header.Uid, e.header.Gid, e.header.Mode = override.uid, override.gid, override.mode
	}
	modified := time.Unix(b.epoch, 0)
	if imagePath != "" {
		err = os.MkdirAll(filepath.Dir(imagePath), 0o755)
		if err != nil {
			return err
		}
		_, err = s.writeAPFS(imagePath, modified)
		return err
	}
	err = os.MkdirAll("build", 0o755)
	if err != nil {
		return err
	}
	outputImage := filepath.Join("build", imageFilename)
	digest, err := s.writeAPFS(outputImage, modified)
	if err != nil {
		return err
	}
	return b.writeXCFramework(outputImage, digest, archive)
}

func (s *system) add(name string, e *entry) error {
	existing := s.entries[name]
	if existing != nil {
		if existing.header.Typeflag == tar.TypeDir && e.header.Typeflag == tar.TypeDir {
			return nil
		}
		return E.New("conflicting path ", name)
	}
	// RootHide's dpkg prefixes absolute link targets with the jailbreak root. Template links
	// are resolved from their location on the mounted data volume.
	if e.header.Typeflag == tar.TypeSymlink && path.IsAbs(e.header.Linkname) {
		guest := "/" + strings.TrimPrefix(name, templateRoot+"/")
		target, err := filepath.Rel(path.Dir(guest), e.header.Linkname)
		if err != nil {
			return E.Cause(err, "make link relative at ", guest)
		}
		e.header.Linkname = target
	}
	parent := path.Dir(name)
	if parent != "." {
		err := s.directory(parent)
		if err != nil {
			return err
		}
	}
	s.entries[name] = e
	return nil
}

func (s *system) directory(name string) error {
	return s.add(name, &entry{header: tar.Header{Typeflag: tar.TypeDir, Mode: 0o755}})
}

func (s *system) file(name string, mode int64, data []byte) error {
	return s.add(name, &entry{header: tar.Header{Typeflag: tar.TypeReg, Mode: mode, Size: int64(len(data))}, data: data})
}

func (s *system) symlink(name string, target string) error {
	return s.add(name, &entry{header: tar.Header{Typeflag: tar.TypeSymlink, Linkname: target, Mode: 0o755}})
}

// systemPath places an installed path: what is below Library/ and private/ belongs to the data volume template.
func systemPath(name string) string {
	for _, directory := range privateAliases {
		if strings.HasPrefix(name, directory+"/") {
			name = "private/" + name
		}
	}
	if strings.HasPrefix(name, "Library/") || strings.HasPrefix(name, "private/") {
		return templateRoot + "/" + name
	}
	return name
}

var manualPage = regexp.MustCompile(`^usr/share/man/man[18]/(.+)\.[18]$`)

// documents returns whether a file is the manual page of a command that the package ships.
func (p pkg) documents(root string, name string) bool {
	page := manualPage.FindStringSubmatch(name)
	if page == nil {
		return false
	}
	for _, directory := range []string{"bin", "sbin", "usr/bin", "usr/sbin", "usr/libexec"} {
		command := directory + "/" + page[1]
		_, err := os.Lstat(filepath.Join(root, command))
		if err == nil && p.ships(command) {
			return true
		}
	}
	return false
}

func (s *system) addTree(p pkg, root string) error {
	unmatched := common.Filter(p.ship, func(pattern string) bool { return !strings.HasPrefix(pattern, "!") })
	err := filepath.WalkDir(root, func(file string, item fs.DirEntry, err error) error {
		if err != nil || file == root {
			return err
		}
		name, err := filepath.Rel(root, file)
		if err != nil || (!p.ships(name) && !p.documents(root, name)) {
			return err
		}
		unmatched = common.Filter(unmatched, func(pattern string) bool { return !shipPatternMatches(pattern, name) })
		info, err := item.Info()
		if err != nil {
			return err
		}
		e := &entry{}
		if info.Mode().IsRegular() {
			stat := info.Sys().(*syscall.Stat_t)
			node := [2]uint64{uint64(stat.Dev), stat.Ino}
			linked := s.files[node]
			if linked != nil {
				return s.add(systemPath(name), linked)
			}
			s.files[node] = e
			e.source = file
		}
		var target string
		if info.Mode()&fs.ModeSymlink != 0 {
			target, err = os.Readlink(file)
			if err != nil {
				return err
			}
		}
		header, err := tar.FileInfoHeader(info, target)
		if err != nil {
			return err
		}
		e.header = tar.Header{Typeflag: header.Typeflag, Linkname: header.Linkname, Mode: header.Mode, Size: header.Size}
		return s.add(systemPath(name), e)
	})
	if err == nil && len(unmatched) > 0 {
		err = E.New("nothing installed matches ", strings.Join(unmatched, ", "))
	}
	return err
}

var frameworkItem = regexp.MustCompile(`^(.+\.framework)/Versions/([^/]+)/([^/]+)$`)

// linkFrameworks links the items of every framework from its top directory, through the current version.
func (s *system) linkFrameworks() error {
	for _, name := range slices.Collect(maps.Keys(s.entries)) {
		item := frameworkItem.FindStringSubmatch(name)
		if item == nil {
			continue
		}
		framework, version, leaf := item[1], item[2], item[3]
		for link, target := range map[string]string{
			framework + "/Versions/Current": version,
			framework + "/" + leaf:          "Versions/Current/" + leaf,
		} {
			if s.entries[link] != nil {
				continue
			}
			err := s.symlink(link, target)
			if err != nil {
				return err
			}
		}
	}
	return nil
}
