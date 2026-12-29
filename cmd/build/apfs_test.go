package main

import (
	"archive/tar"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestWriteAPFS(t *testing.T) {
	s := &system{entries: make(map[string]*entry), files: make(map[[2]uint64]*entry)}
	for _, dir := range []string{"bin", "usr/bin", "System/Library/CoreServices", "empty"} {
		if err := s.directory(dir); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.file("System/Library/CoreServices/SystemVersion.plist", 0o644, nil); err != nil {
		t.Fatal(err)
	}
	small := []byte("hello world\n")
	if err := s.file("usr/share/greeting.txt", 0o644, small); err != nil {
		t.Fatal(err)
	}
	macho := make([]byte, 20000)
	binary.LittleEndian.PutUint32(macho[0:], 0xfeedfacf)
	for i := 4; i < len(macho); i++ {
		macho[i] = byte(i)
	}
	linked := &entry{
		header: tar.Header{Typeflag: tar.TypeReg, Mode: 0o4755, Size: int64(len(macho))},
		data:   macho,
	}
	for _, name := range []string{"usr/bin/chfn", "usr/bin/chpass", "usr/bin/chsh"} {
		if err := s.add(name, linked); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.symlink("bin/sh", "/bin/bash"); err != nil {
		t.Fatal(err)
	}
	s.entries["empty"].header.Uid = 213
	s.entries["empty"].header.Gid = 80
	s.entries["empty"].header.Mode = 0o1777

	dir := t.TempDir()
	img1 := filepath.Join(dir, "one.apfs")
	img2 := filepath.Join(dir, "two.apfs")
	modified := time.Unix(1700000000, 0).UTC()

	d1, err := s.writeAPFS(img1, modified)
	if err != nil {
		t.Fatal(err)
	}
	d2, err := s.writeAPFS(img2, modified)
	if err != nil {
		t.Fatal(err)
	}
	if d1 != d2 || len(d1) != 64 {
		t.Fatalf("unexpected digests: %q vs %q", d1, d2)
	}
	b1, err := os.ReadFile(img1)
	if err != nil {
		t.Fatal(err)
	}
	b2, err := os.ReadFile(img2)
	if err != nil {
		t.Fatal(err)
	}
	if sha256.Sum256(b1) != sha256.Sum256(b2) {
		t.Fatal("APFS output is not deterministic")
	}

	idx := bytes.Index(b1, macho)
	if idx < 0 {
		t.Fatal("Mach-O payload missing from image")
	}
	if idx%16384 != 0 {
		t.Fatalf("Mach-O offset %d is not 16 KiB aligned", idx)
	}
	tailStart := idx + len(macho)
	tailEnd := ((tailStart + 16383) / 16384) * 16384
	for off := tailStart; off < tailEnd; off++ {
		if b1[off] != 0 {
			t.Fatalf("non-zero byte %#x in 16 KiB tail page at offset %d", b1[off], off)
		}
	}

	if runtime.GOOS == "darwin" {
		out, err := exec.Command("/sbin/fsck_apfs", "-n", "-W", "-s", img1).CombinedOutput()
		if err != nil {
			t.Fatalf("fsck_apfs failed: %v\n%s", err, out)
		}
	}
}
