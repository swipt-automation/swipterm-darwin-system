package main

import (
	"cmp"
	"encoding/binary"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

type class struct {
	address, parent, library, name string
}

// classTable encodes the Objective-C classes of macOS with the libraries that they are in and their superclasses, which
// the text stubs of the SDK do not have. The runner maps it into memory. Layout, little-endian:
//
//	uint32 count
//	classes { uint32 name; uint32 library; uint32 parent }[count], sorted by name bytes
//	strings  NUL-terminated; name and library are offsets into the table, and parent is a one-based index or 0
func (b *builder) classTable() ([]byte, error) {
	program := filepath.Join(b.work, "build", "darwin_classes")
	err := tool.Run(exec.Command(b.cc, "-isysroot", b.sdk, "-fblocks", "-lobjc", filepath.Join(b.repository, "tools/classes.c"), "-o", program))
	if err != nil {
		return nil, err
	}
	output, err := tool.Output(exec.Command(program))
	if err != nil {
		return nil, err
	}
	var classes []class
	for line := range strings.SplitSeq(output, "\n") {
		fields := strings.SplitN(line, "\t", 4)
		if len(fields) != 4 {
			return nil, E.New("invalid class record: ", line)
		}
		classes = append(classes, class{fields[0], fields[1], fields[2], fields[3]})
	}
	slices.SortFunc(classes, func(a, b class) int {
		return cmp.Or(cmp.Compare(a.name, b.name), cmp.Compare(a.library, b.library))
	})
	indices := make(map[string]uint32, len(classes))
	for index, c := range classes {
		indices[c.address] = uint32(index + 1)
	}
	table := binary.LittleEndian.AppendUint32(nil, uint32(len(classes)))
	var pool []byte
	offsets := make(map[string]uint32)
	intern := func(value string) uint32 {
		offset, interned := offsets[value]
		if !interned {
			offset = uint32(4 + 12*len(classes) + len(pool))
			offsets[value] = offset
			pool = append(append(pool, value...), 0)
		}
		return offset
	}
	for _, c := range classes {
		table = binary.LittleEndian.AppendUint32(table, intern(c.name))
		table = binary.LittleEndian.AppendUint32(table, intern(c.library))
		table = binary.LittleEndian.AppendUint32(table, indices[c.parent])
	}
	return append(table, pool...), nil
}
