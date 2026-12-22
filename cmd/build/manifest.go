package main

import (
	"archive/tar"
	"encoding/binary"
	"slices"
	"strings"
)

// The manifest, a file of its own at the top of the system, gives the runtime the owner, group and full mode of every
// node, which the host does not keep. Layout, little-endian:
//
//	header  { char magic[4] = "SWDM"; uint32 version = 1; uint32 count; uint32 strings_size }
//	entries { uint32 path; uint32 uid; uint32 gid; uint32 mode }[count], sorted by path bytes
//	strings  NUL-terminated paths relative to the system root ("" is the root); path is an offset here
const (
	manifestVersion = 1
	modeDirectory   = 0o040000
	modeRegular     = 0o100000
	modeSymlink     = 0o120000
)

type manifestEntry struct {
	path string
	uid  uint32
	gid  uint32
	mode uint32
}

func (s *system) manifest() []byte {
	entries := []manifestEntry{{path: "", mode: modeDirectory | 0o755}}
	for name, e := range s.entries {
		kind := uint32(modeRegular)
		switch e.header.Typeflag {
		case tar.TypeDir:
			kind = modeDirectory
		case tar.TypeSymlink:
			kind = modeSymlink
		}
		entries = append(entries, manifestEntry{
			path: name,
			uid:  uint32(int32(e.header.Uid)),
			gid:  uint32(int32(e.header.Gid)),
			mode: kind | uint32(e.header.Mode),
		})
	}
	slices.SortFunc(entries, func(a manifestEntry, b manifestEntry) int {
		return strings.Compare(a.path, b.path)
	})
	var pool []byte
	table := make([]byte, 0, len(entries)*16)
	for _, e := range entries {
		table = binary.LittleEndian.AppendUint32(table, uint32(len(pool)))
		table = binary.LittleEndian.AppendUint32(table, e.uid)
		table = binary.LittleEndian.AppendUint32(table, e.gid)
		table = binary.LittleEndian.AppendUint32(table, e.mode)
		pool = append(append(pool, e.path...), 0)
	}
	output := []byte("SWDM")
	output = binary.LittleEndian.AppendUint32(output, manifestVersion)
	output = binary.LittleEndian.AppendUint32(output, uint32(len(entries)))
	output = binary.LittleEndian.AppendUint32(output, uint32(len(pool)))
	return append(append(output, table...), pool...)
}
