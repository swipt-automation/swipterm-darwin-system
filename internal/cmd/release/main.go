package main

import (
	"crypto/sha256"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	F "github.com/sagernet/sing/common/format"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

const (
	manifestPath  = "Package.swift"
	frameworkName = "LibSwiptermDarwinSystem"
)

var (
	versionPattern = regexp.MustCompile(`^(\d+)\.(\d+)\.(\d+)$`)
	errUsage       = E.New("usage: release resolve [VERSION] | release upload BINARY_TAG | release publish VERSION BINARY_TAG | release manifest [-repository OWNER/NAME -binary-tag BINARY_TAG] [-output FILE]")
)

type version [3]int64

func parseVersion(value string) (version, bool) {
	match := versionPattern.FindStringSubmatch(value)
	if match == nil {
		return version{}, false
	}
	var parsed version
	for index := range parsed {
		number, err := strconv.ParseInt(match[index+1], 10, 64)
		if err != nil {
			return version{}, false
		}
		parsed[index] = number
	}
	return parsed, true
}

func (v version) String() string {
	return F.ToString(v[0], ".", v[1], ".", v[2])
}

func main() {
	if len(os.Args) < 2 {
		log.Fatal(errUsage)
	}
	var err error
	switch os.Args[1] {
	case "resolve":
		err = resolve(os.Args[2:])
	case "upload":
		err = upload(os.Args[2:])
	case "publish":
		err = publish(os.Args[2:])
	case "manifest":
		err = manifest(os.Args[2:])
	default:
		err = errUsage
	}
	if err != nil {
		log.Fatal(err)
	}
}

func resolve(arguments []string) error {
	if len(arguments) > 1 {
		return errUsage
	}
	requested := ""
	if len(arguments) == 1 {
		requested = arguments[0]
	}
	remote, err := tool.Output(exec.Command("git", "ls-remote", "--tags", "--refs", "origin"))
	if err != nil {
		return err
	}
	tags := common.Map(strings.Fields(remote), func(field string) string {
		return strings.TrimPrefix(field, "refs/tags/")
	})
	nextVersion, err := resolveVersion(requested, tags, time.Now().UTC())
	if err != nil {
		return err
	}
	tag, err := binaryRelease.Tag()
	if err != nil {
		return err
	}
	current, err := getRelease(tag)
	if err != nil {
		return err
	}
	result := F.ToString(
		"VERSION=", nextVersion, "\n",
		"BINARY_TAG=", tag, "\n",
		"BINARY_EXISTS=", current.complete(binaryRelease.files), "\n",
	)
	_, err = os.Stdout.WriteString(result)
	return err
}

func resolveVersion(requested string, tags []string, now time.Time) (version, error) {
	versions := common.FilterNotDefault(common.Map(tags, func(tag string) version {
		parsed, _ := parseVersion(tag)
		return parsed
	}))
	var latest version
	if len(versions) > 0 {
		latest = slices.MaxFunc(versions, func(left version, right version) int {
			return slices.Compare(left[:], right[:])
		})
		resume := requested == latest.String()
		if requested == "" {
			current, err := getRelease(latest.String())
			if err != nil {
				return version{}, err
			}
			resume = current == nil || current.IsDraft
		}
		if resume {
			err := tool.Run(exec.Command("git", "fetch", "--no-tags", "origin", "refs/tags/"+latest.String()))
			if err != nil {
				return version{}, err
			}
			parent, err := tool.Output(exec.Command("git", "show", "-s", "--format=%P", "FETCH_HEAD"))
			if err != nil {
				return version{}, err
			}
			commit, err := tool.Output(exec.Command("git", "rev-parse", "HEAD"))
			if err != nil {
				return version{}, err
			}
			if parent == commit {
				return latest, nil
			}
		}
	}
	var next version
	if requested != "" {
		parsed, ok := parseVersion(requested)
		if !ok {
			return version{}, E.New("version must be MAJOR.MINOR.PATCH: ", requested)
		}
		next = parsed
	} else {
		if len(versions) == 0 {
			return version{}, E.New("no version tag to derive MAJOR.MINOR from; pass a version")
		}
		today := now.Format("20060102")
		revision := int64(1)
		if patch := strconv.FormatInt(latest[2], 10); strings.HasPrefix(patch, today) && len(patch) > len(today) {
			previous, err := strconv.ParseInt(patch[len(today):], 10, 64)
			if err != nil {
				return version{}, err
			}
			revision = previous + 1
		}
		patch, err := strconv.ParseInt(fmt.Sprintf("%s%02d", today, revision), 10, 64)
		if err != nil {
			return version{}, err
		}
		next = version{latest[0], latest[1], patch}
	}
	if len(versions) > 0 && slices.Compare(next[:], latest[:]) <= 0 {
		return version{}, E.New("version must be newer than ", latest, ": ", next)
	}
	return next, nil
}

func manifest(arguments []string) error {
	flags := flag.NewFlagSet("manifest", flag.ContinueOnError)
	repository := flags.String("repository", "", "GitHub repository that publishes the binary")
	binaryTag := flags.String("binary-tag", "", "release tag of the binary framework")
	output := flags.String("output", manifestPath, "destination for the generated manifest")
	err := flags.Parse(arguments)
	if err != nil {
		return err
	}
	if flags.NArg() != 0 || (*repository == "") != (*binaryTag == "") {
		return errUsage
	}
	return writeManifest(*repository, *binaryTag, *output, "")
}

func checksum(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hash := sha256.New()
	_, err = io.Copy(hash, file)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

func writeManifest(repository string, binaryTag string, output string, digest string) error {
	content, err := os.ReadFile(manifestPath)
	if err != nil {
		return err
	}
	frameworkPath := "Frameworks/" + frameworkName + ".xcframework"
	location := regexp.MustCompile(`(?m)^([ \t]*)(?:path: "` + regexp.QuoteMeta(frameworkPath) + `"|url: "[^"\n]*/` +
		regexp.QuoteMeta(frameworkName) + `\.xcframework\.zip",\n[ \t]*checksum: "[^"\n]*")$`)
	if len(location.FindAllIndex(content, -1)) != 1 {
		return E.New(manifestPath, " must declare the ", frameworkName, " binary target by exactly one path or url and checksum")
	}
	replacement := `${1}path: "` + frameworkPath + `"`
	if repository != "" {
		if digest == "" {
			digest, err = checksum("build/" + frameworkName + ".xcframework.zip")
			if err != nil {
				return err
			}
		}
		replacement = F.ToString(
			`${1}url: "https://github.com/`, repository, "/releases/download/", binaryTag, "/", frameworkName, `.xcframework.zip",`, "\n",
			`${1}checksum: "`, digest, `"`,
		)
	}
	content = location.ReplaceAll(content, []byte(replacement))
	return os.WriteFile(output, content, 0o644)
}
