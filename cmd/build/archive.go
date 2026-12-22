package main

import (
	"archive/tar"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"time"

	E "github.com/sagernet/sing/common/exceptions"
)

// write produces the archive of the system and its digest.
func (s *system) write(epoch int64) error {
	err := os.MkdirAll(filepath.Dir(outputPath), 0o755)
	if err != nil {
		return err
	}
	temporary := outputPath + ".partial"
	file, err := os.Create(temporary)
	if err != nil {
		return err
	}
	compressor := exec.Command("zstd", "-q", "-19", "-T0", "-c")
	compressor.Stdout = file
	compressor.Stderr = os.Stderr
	input, err := compressor.StdinPipe()
	if err == nil {
		err = compressor.Start()
	}
	hash := sha256.New()
	if err == nil {
		err = E.Errors(s.writeTar(io.MultiWriter(input, hash), time.Unix(epoch, 0)), input.Close(), compressor.Wait())
	}
	err = E.Errors(err, file.Close())
	if err == nil {
		err = os.Rename(temporary, outputPath)
	}
	if err != nil {
		os.Remove(temporary)
		return err
	}
	return os.WriteFile(digestPath, []byte(hex.EncodeToString(hash.Sum(nil))), 0o644)
}

func (s *system) writeTar(output io.Writer, modified time.Time) error {
	writer := tar.NewWriter(output)
	written := make(map[*entry]string)
	for _, name := range slices.Sorted(maps.Keys(s.entries)) {
		e := s.entries[name]
		header := e.header
		header.Name, header.ModTime, header.Format = name, modified, tar.FormatPAX
		if header.Typeflag == tar.TypeDir {
			header.Name += "/"
		}
		first, linked := written[e]
		if linked {
			header.Typeflag, header.Linkname, header.Size = tar.TypeLink, first, 0
		}
		err := writer.WriteHeader(&header)
		if err != nil {
			return err
		}
		if linked {
			continue
		}
		written[e] = name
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

func copyContent(writer io.Writer, path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = io.Copy(writer, file)
	return err
}
