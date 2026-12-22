package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/md5"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"time"

	E "github.com/sagernet/sing/common/exceptions"

	"golang.org/x/sync/errgroup"
)

const (
	packageName = "io.nekohasekai.swipterm.darwin-system"
	// Where a package installs the system, below the root of the jailbreak.
	installPath  = "usr/lib/swipterm/darwin-system/"
	digestPath   = "digest"
	outputPath   = "build"
	metadataPath = outputPath + "/metadata.json"
)

type debTarget struct {
	architecture string
	// The root of the jailbreak in the package.
	root string
}

var debTargets = []debTarget{
	{"iphoneos-arm64", "./var/jb/"},
	{"iphoneos-arm64e", "./"},
}

// The entry of a package in the release that the package repository indexes.
type debMetadata struct {
	Asset   string `json:"asset"`
	Control string `json:"control"`
	Size    int    `json:"size"`
	MD5     string `json:"md5"`
	SHA1    string `json:"sha1"`
	SHA256  string `json:"sha256"`
	SHA512  string `json:"sha512"`
}

// write produces the packages that install the system, and their metadata.
func (s *system) write(version string, modified time.Time) error {
	hash := sha256.New()
	err := s.writeTar(hash, modified, "")
	if err != nil {
		return err
	}
	// The runtime tells systems apart by the digest, which like the manifest is not a part of the system.
	err = s.file(digestPath, 0o644, []byte(hex.EncodeToString(hash.Sum(nil))))
	if err != nil {
		return err
	}
	err = os.MkdirAll(outputPath, 0o755)
	if err != nil {
		return err
	}
	var installedSize int64
	counted := make(map[*entry]bool)
	for _, e := range s.entries {
		if !counted[e] {
			counted[e] = true
			installedSize += e.header.Size
		}
	}
	packages := make([]debMetadata, len(debTargets))
	var group errgroup.Group
	for index, target := range debTargets {
		group.Go(func() error {
			var err error
			packages[index], err = s.writeDeb(target, version, installedSize, modified)
			return err
		})
	}
	err = group.Wait()
	if err != nil {
		return err
	}
	content, err := json.Marshal(map[string]any{"packages": packages})
	if err != nil {
		return err
	}
	return os.WriteFile(metadataPath, append(content, '\n'), 0o644)
}

func (s *system) writeDeb(target debTarget, version string, installedSize int64, modified time.Time) (debMetadata, error) {
	var data bytes.Buffer
	compressor := exec.Command("zstd", "-q", "-19", "-T0", "-c")
	compressor.Stdout = &data
	compressor.Stderr = os.Stderr
	input, err := compressor.StdinPipe()
	if err == nil {
		err = compressor.Start()
	}
	if err != nil {
		return debMetadata{}, err
	}
	err = E.Errors(s.writeTar(input, modified, target.root+installPath), input.Close(), compressor.Wait())
	if err != nil {
		return debMetadata{}, err
	}
	control := fmt.Sprintf(`Package: %s
Name: Swipterm macOS Base System
Version: %s
Architecture: %s
Maintainer: nekohasekai <i@sekai.icu>
Author: nekohasekai <i@sekai.icu>
Section: System
Priority: optional
Depends: firmware (>= 15.0)
Installed-Size: %d
Homepage: https://github.com/swipt-automation/swipterm-darwin-system
Description: The system of the macOS containers of Swipterm.
`, packageName, version, target.architecture, (installedSize+1023)/1024)
	var controlArchive bytes.Buffer
	compressed := gzip.NewWriter(&controlArchive)
	writer := tar.NewWriter(compressed)
	err = writer.WriteHeader(installedHeader(tar.Header{
		Typeflag: tar.TypeReg, Name: "./control", Size: int64(len(control)), ModTime: modified,
	}))
	if err == nil {
		_, err = writer.Write([]byte(control))
	}
	err = E.Errors(err, writer.Close(), compressed.Close())
	if err != nil {
		return debMetadata{}, err
	}
	deb := []byte("!<arch>\n")
	for _, member := range []struct {
		name    string
		content []byte
	}{
		{"debian-binary", []byte("2.0\n")},
		{"control.tar.gz", controlArchive.Bytes()},
		{"data.tar.zst", data.Bytes()},
	} {
		deb = fmt.Appendf(deb, "%-16s%-12d%-6d%-6d%-8s%-10d`\n", member.name, modified.Unix(), 0, 0, "100644", len(member.content))
		deb = append(deb, member.content...)
		if len(member.content)%2 != 0 {
			deb = append(deb, '\n')
		}
	}
	metadata := debMetadata{
		Asset:   "swipterm-darwin-system-" + target.architecture + ".deb",
		Control: control,
		Size:    len(deb),
		MD5:     fmt.Sprintf("%x", md5.Sum(deb)),
		SHA1:    fmt.Sprintf("%x", sha1.Sum(deb)),
		SHA256:  fmt.Sprintf("%x", sha256.Sum256(deb)),
		SHA512:  fmt.Sprintf("%x", sha512.Sum512(deb)),
	}
	return metadata, os.WriteFile(filepath.Join(outputPath, metadata.Asset), deb, 0o644)
}

// writeTar writes the system with the attributes of the guest, or as a package installs it at root.
func (s *system) writeTar(output io.Writer, modified time.Time, root string) error {
	writer := tar.NewWriter(output)
	for index, character := range root {
		if character != '/' {
			continue
		}
		err := writer.WriteHeader(installedHeader(tar.Header{Typeflag: tar.TypeDir, Name: root[:index+1], ModTime: modified}))
		if err != nil {
			return err
		}
	}
	written := make(map[*entry]string)
	for _, name := range slices.Sorted(maps.Keys(s.entries)) {
		e := s.entries[name]
		header := e.header
		header.Name, header.ModTime, header.Format = root+name, modified, tar.FormatPAX
		if header.Typeflag == tar.TypeDir {
			header.Name += "/"
		}
		first, linked := written[e]
		if linked {
			header.Typeflag, header.Linkname, header.Size = tar.TypeLink, first, 0
		}
		if root != "" {
			header = *installedHeader(header)
		}
		err := writer.WriteHeader(&header)
		if err != nil {
			return err
		}
		if linked {
			continue
		}
		written[e] = header.Name
		if e.source == "" {
			_, err = writer.Write(e.data)
		} else {
			err = copyContent(writer, e.source)
		}
		if err != nil {
			return err
		}
	}
	return writer.Close()
}

// The host cannot hold the attributes of the guest, which the manifest has: root owns what a package installs, and
// everyone reads it.
func installedHeader(header tar.Header) *tar.Header {
	header.Uid, header.Gid, header.Uname, header.Gname, header.Format = 0, 0, "root", "wheel", tar.FormatGNU
	if header.Typeflag == tar.TypeReg && header.Mode&0o111 == 0 {
		header.Mode = 0o644
	} else {
		header.Mode = 0o755
	}
	return &header
}

func copyContent(writer io.Writer, path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = io.Copy(writer, file)
	return err
}
