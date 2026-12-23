package main

import (
	"archive/tar"
	"crypto/sha256"
	"encoding/hex"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"time"
)

func (s *system) writeSwiftPackage(modified time.Time) error {
	const output = "build/SwiptermDarwinSystem"
	const root = output + "/Sources/SwiptermDarwinSystem/darwin-system"
	err := os.RemoveAll(output)
	if err == nil {
		err = os.CopyFS(output, os.DirFS("swift"))
	}
	if err == nil {
		err = os.Mkdir(root, 0o755)
	}
	if err != nil {
		return err
	}
	// The digest identifies the guest system by its tar stream, including the original permissions and hard links.
	hash := sha256.New()
	writer := tar.NewWriter(hash)
	written := make(map[*entry]string)
	empty := make(map[string]bool)
	for _, name := range slices.Sorted(maps.Keys(s.entries)) {
		e := s.entries[name]
		header := e.header
		header.Name, header.ModTime, header.Format = name, modified, tar.FormatPAX
		if header.Typeflag == tar.TypeDir {
			header.Name += "/"
		}
		if first, linked := written[e]; linked {
			header.Typeflag, header.Linkname, header.Size = tar.TypeLink, first, 0
		} else {
			written[e] = name
		}
		err = writer.WriteHeader(&header)
		if err != nil {
			return err
		}
		path := filepath.Join(root, name)
		delete(empty, filepath.Dir(path))
		switch header.Typeflag {
		case tar.TypeDir:
			err = os.Mkdir(path, 0o755)
			empty[path] = true
		case tar.TypeSymlink:
			err = os.Symlink(header.Linkname, path)
		case tar.TypeLink:
			err = os.Link(filepath.Join(root, header.Linkname), path)
		case tar.TypeReg:
			data := e.data
			if e.source != "" {
				data, err = os.ReadFile(e.source)
				if err != nil {
					return err
				}
			}
			mode := os.FileMode(0o644)
			if header.Mode&0o111 != 0 {
				mode = 0o755
			}
			err = os.WriteFile(path, data, mode)
			if err == nil {
				_, err = writer.Write(data)
			}
		}
		if err != nil {
			return err
		}
	}
	err = writer.Close()
	if err != nil {
		return err
	}
	for path := range empty {
		err = os.WriteFile(filepath.Join(path, ".keep"), nil, 0o644)
		if err != nil {
			return err
		}
	}
	return os.WriteFile(filepath.Join(root, "digest"), []byte(hex.EncodeToString(hash.Sum(nil))), 0o644)
}
