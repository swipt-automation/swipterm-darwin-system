package main

import (
	"archive/tar"
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"hash/crc32"
	"maps"
	"os"
	"path"
	"slices"
	"time"

	E "github.com/sagernet/sing/common/exceptions"
)

const (
	apfsBlockSize         = 4096
	apfsPageBlocks        = 4
	apfsBlocksPerChunk    = 32768
	apfsChunksPerCIB      = 126
	apfsCIBsPerCAB        = 507
	apfsIPBMTxMult        = 16
	apfsMaxKeysPerNode    = 256
	apfsBTreeHeaderSize   = 56
	apfsBTreeInfoSize     = 40
	apfsBTOffsetInvalid   = 0xFFFF
	apfsSpacemanStructSz  = 2520
	apfsRootDirParent     = 1
	apfsRootIno           = 2
	apfsPrivDirIno        = 3
	apfsMinUserIno        = 16
	apfsOIDNXSuperblock   = 1
	apfsOIDSpaceman       = 1024
	apfsOIDReaper         = 1025
	apfsOIDVolume         = 1026
	apfsOIDSFQIP          = 1027
	apfsOIDSFQMain        = 1028
	apfsOIDFirstVirtual   = 1029
	apfsNXMagic           = 0x4253584E
	apfsVolMagic          = 0x42535041
	apfsNXIncompatV2      = 0x2
	apfsObjVirtual        = 0x00000000
	apfsObjPhysical       = 0x40000000
	apfsObjEphemeral      = 0x80000000
	apfsObjTypeNXSB       = 0x00000001
	apfsObjTypeBTree      = 0x00000002
	apfsObjTypeBTreeNode  = 0x00000003
	apfsObjTypeSpaceman   = 0x00000005
	apfsObjTypeCIB        = 0x00000007
	apfsObjTypeSFQ        = 0x00000009
	apfsObjTypeOMap       = 0x0000000B
	apfsObjTypeCPM        = 0x0000000C
	apfsObjTypeFS         = 0x0000000D
	apfsObjTypeFSTree     = 0x0000000E
	apfsObjTypeBlockRef   = 0x0000000F
	apfsObjTypeSnapMeta   = 0x00000010
	apfsObjTypeReaper     = 0x00000011
	apfsCPMLast           = 0x00000001
	apfsSMFlagVersioned   = 0x00000001
	apfsNRBHMFlag         = 0x00000001
	apfsOMapManual        = 0x00000001
	apfsBTNodeRoot        = 0x0001
	apfsBTNodeLeaf        = 0x0002
	apfsBTNodeFixedKV     = 0x0004
	apfsBTreeSeqInsert    = 0x00000002
	apfsBTreeAllowGhosts  = 0x00000004
	apfsBTreeEphemeral    = 0x00000008
	apfsBTreePhysical     = 0x00000010
	apfsBTreeKVNonAligned = 0x00000040
	apfsFeatHardlinkMap   = 0x2
	apfsIncompatCaseInsen = 0x1
	apfsFSUnencrypted     = 0x1
	apfsInodeNoRsrcFork   = 0x8000
	apfsTypeExtent        = 2
	apfsTypeInode         = 3
	apfsTypeXattr         = 4
	apfsTypeSiblingLink   = 5
	apfsTypeDStreamID     = 6
	apfsTypeFileExtent    = 8
	apfsTypeDirRec        = 9
	apfsTypeSiblingMap    = 12
	apfsDRecExtSiblingID  = 1
	apfsInoExtName        = 4
	apfsInoExtDStream     = 8
	apfsXFDoNotCopy       = 0x02
	apfsXFUserField       = 0x20
	apfsXattrEmbedded     = 0x0002
	apfsXattrFSOwned      = 0x0004
	apfsKindNew           = 1
	apfsModeDir           = 0o040000
	apfsModeReg           = 0o100000
	apfsModeLnk           = 0o120000
	apfsDTDir             = 4
	apfsDTReg             = 8
	apfsDTLnk             = 10
	apfsSymlinkXattr      = "com.apple.fs.symlink"
	apfsDigestPath        = "digest"
)

var apfsCRC32CTable = crc32.MakeTable(crc32.Castagnoli)

type apfsKV struct {
	key []byte
	val []byte
}

type apfsBTreeSpec struct {
	storage      uint32
	subtype      uint32
	btFlags      uint32
	fixedKV      bool
	fixedKeySize uint32
	fixedValSize uint32
}

type apfsBTreeNode struct {
	oid   uint64
	paddr uint64
	page  []byte
}

type apfsBTreeResult struct {
	rootOID   uint64
	rootPaddr uint64
	nodes     []apfsBTreeNode
}

type apfsExtent struct {
	paddr  uint64
	blocks uint64
	owner  uint64
}

type apfsFile struct {
	entry       *entry
	ino         uint64
	data        []byte
	links       []apfsLink
	align16K    bool
	physBlock   uint64
	allocBlocks uint64
}

type apfsLink struct {
	parentIno uint64
	name      string
	siblingID uint64
}

func (s *system) digest(modified time.Time) (string, [32]byte, error) {
	hash := sha256.New()
	writer := tar.NewWriter(hash)
	written := make(map[*entry]string)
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
		err := writer.WriteHeader(&header)
		if err != nil {
			return "", [32]byte{}, err
		}
		if header.Typeflag == tar.TypeReg {
			data, err := e.bytes()
			if err != nil {
				return "", [32]byte{}, err
			}
			_, err = writer.Write(data)
			if err != nil {
				return "", [32]byte{}, err
			}
		}
	}
	err := writer.Close()
	if err != nil {
		return "", [32]byte{}, err
	}
	var sum [32]byte
	copy(sum[:], hash.Sum(nil))
	return hex.EncodeToString(sum[:]), sum, nil
}

func (e *entry) bytes() ([]byte, error) {
	if e.source != "" {
		return os.ReadFile(e.source)
	}
	return e.data, nil
}

func (s *system) writeAPFS(outputPath string, modified time.Time) (string, error) {
	digestHex, digestSum, err := s.digest(modified)
	if err != nil {
		return "", err
	}
	entries := maps.Clone(s.entries)
	entries[apfsDigestPath] = &entry{
		header: tar.Header{Typeflag: tar.TypeReg, Mode: 0o644, Size: int64(len(digestHex))},
		data:   []byte(digestHex),
	}

	nxUUID := deriveUUID("swipterm-darwin-system:container:", digestSum)
	volUUID := deriveUUID("swipterm-darwin-system:volume:", digestSum)
	nowNS := uint64(modified.UnixNano())

	names := slices.Sorted(maps.Keys(entries))
	dirIno := map[string]uint64{".": apfsRootIno}
	dirChildren := map[uint64]int32{apfsRootIno: 0}
	nextObjID := uint64(apfsMinUserIno)

	var (
		numFiles    uint64
		numDirs     uint64
		numSymlinks uint64
		regFiles    []*apfsFile
		regByEntry  = make(map[*entry]*apfsFile)
	)
	type dirRecord struct {
		ino       uint64
		parentIno uint64
		name      string
		e         *entry
	}
	var dirs []dirRecord
	type linkRecord struct {
		ino       uint64
		parentIno uint64
		name      string
		e         *entry
	}
	var symlinks []linkRecord

	for _, name := range names {
		base := path.Base(name)
		if err := validateAPFSName(base); err != nil {
			return "", err
		}
		parentIno, ok := dirIno[path.Dir(name)]
		if !ok {
			return "", E.New("missing parent directory for ", name)
		}
		dirChildren[parentIno]++
		e := entries[name]
		switch e.header.Typeflag {
		case tar.TypeDir:
			ino := nextObjID
			nextObjID++
			dirIno[name] = ino
			dirChildren[ino] = 0
			dirs = append(dirs, dirRecord{ino: ino, parentIno: parentIno, name: base, e: e})
			numDirs++
		case tar.TypeSymlink:
			ino := nextObjID
			nextObjID++
			symlinks = append(symlinks, linkRecord{ino: ino, parentIno: parentIno, name: base, e: e})
			numSymlinks++
		case tar.TypeReg:
			f := regByEntry[e]
			if f == nil {
				data, err := e.bytes()
				if err != nil {
					return "", E.Cause(err, "read ", name)
				}
				ino := nextObjID
				nextObjID++
				f = &apfsFile{
					entry:    e,
					ino:      ino,
					data:     data,
					align16K: len(data) > apfsBlockSize || isMachO(data),
				}
				regByEntry[e] = f
				regFiles = append(regFiles, f)
				numFiles++
			}
			f.links = append(f.links, apfsLink{parentIno: parentIno, name: base})
		default:
			return "", E.New("unsupported entry type at ", name)
		}
	}

	for _, f := range regFiles {
		if len(f.links) > 1 {
			for i := range f.links {
				f.links[i].siblingID = nextObjID
				nextObjID++
			}
		}
	}

	var smallFiles, alignedFiles []*apfsFile
	for _, f := range regFiles {
		if len(f.data) == 0 {
			continue
		}
		if f.align16K {
			alignedFiles = append(alignedFiles, f)
		} else {
			smallFiles = append(smallFiles, f)
		}
	}

	type layout struct {
		totalBlocks   uint64
		chunkCount    uint32
		cibCount      uint32
		xpDescBlocks  uint32
		xpDataBlocks  uint32
		xpDescBase    uint64
		xpDataBase    uint64
		ipBMBase      uint64
		ipBase        uint64
		ipBlockCount  uint32
		metaStart     uint64
		dataBlocks    uint64
		extents       []apfsExtent
		fsTree        apfsBTreeResult
		extRefTree    apfsBTreeResult
		snapMetaPaddr uint64
		volOMapTree   apfsBTreeResult
		volOMapPaddr  uint64
		vsbPaddr      uint64
		nxOMapTree    apfsBTreeResult
		nxOMapPaddr   uint64
		nextContOID   uint64
		allocBits     []uint64
	}

	buildLayout := func(chunkCount uint32, xpDescBlocks uint32, xpDataBlocks uint32) layout {
		cibCount := (chunkCount + apfsChunksPerCIB - 1) / apfsChunksPerCIB
		xpDescBase := uint64(1)
		xpDataBase := xpDescBase + uint64(xpDescBlocks)
		ipBMBase := xpDataBase + uint64(xpDataBlocks)
		ipBase := ipBMBase + apfsIPBMTxMult
		// Apple fsck_apfs requires sm_ip_block_count == (chunk_count + cib_count) * 3.
		ipBlockCount := (chunkCount + cibCount) * 3
		metaStart := ipBase + uint64(ipBlockCount)

		cursor := metaStart
		var extents []apfsExtent
		var dataBlocks uint64
		var allocRanges [][2]uint64
		allocRanges = append(allocRanges, [2]uint64{0, metaStart})

		for _, f := range smallFiles {
			blocks := uint64((len(f.data) + apfsBlockSize - 1) / apfsBlockSize)
			f.physBlock = cursor
			f.allocBlocks = blocks
			extents = append(extents, apfsExtent{paddr: cursor, blocks: blocks, owner: f.ino})
			allocRanges = append(allocRanges, [2]uint64{cursor, cursor + blocks})
			cursor += blocks
			dataBlocks += blocks
		}
		if len(alignedFiles) > 0 {
			cursor = alignUp(cursor, apfsPageBlocks)
			for _, f := range alignedFiles {
				blocks := uint64((len(f.data) + apfsBlockSize - 1) / apfsBlockSize)
				f.physBlock = cursor
				f.allocBlocks = blocks
				extents = append(extents, apfsExtent{paddr: cursor, blocks: blocks, owner: f.ino})
				allocRanges = append(allocRanges, [2]uint64{cursor, cursor + blocks})
				cursor += alignUp(blocks, apfsPageBlocks)
				dataBlocks += blocks
			}
		}

		fsRecords := make([]apfsKV, 0, 4+len(dirs)*2+len(symlinks)*3+len(regFiles)*5)
		fsRecords = append(fsRecords,
			apfsKV{key: encodeDirRecKey(apfsRootDirParent, "private-dir"), val: encodeDirRecVal(apfsPrivDirIno, nowNS, apfsDTDir, 0)},
			apfsKV{key: encodeDirRecKey(apfsRootDirParent, "root"), val: encodeDirRecVal(apfsRootIno, nowNS, apfsDTDir, 0)},
			apfsKV{
				key: encodeJKey(apfsRootIno, apfsTypeInode),
				val: encodeInodeVal(apfsRootDirParent, apfsRootIno, nowNS, dirChildren[apfsRootIno], 0, 0, apfsModeDir|0o755, "root", nil),
			},
			apfsKV{
				key: encodeJKey(apfsPrivDirIno, apfsTypeInode),
				val: encodeInodeVal(apfsRootDirParent, apfsPrivDirIno, nowNS, 0, 0, 0, apfsModeDir|0o644, "private-dir", nil),
			},
		)

		for _, d := range dirs {
			mode := apfsModeDir | uint16(d.e.header.Mode&0o7777)
			fsRecords = append(fsRecords,
				apfsKV{
					key: encodeJKey(d.ino, apfsTypeInode),
					val: encodeInodeVal(d.parentIno, d.ino, nowNS, dirChildren[d.ino], uint32(d.e.header.Uid), uint32(d.e.header.Gid), mode, d.name, nil),
				},
				apfsKV{
					key: encodeDirRecKey(d.parentIno, d.name),
					val: encodeDirRecVal(d.ino, nowNS, apfsDTDir, 0),
				},
			)
		}

		for _, l := range symlinks {
			mode := apfsModeLnk | uint16(l.e.header.Mode&0o7777)
			fsRecords = append(fsRecords,
				apfsKV{
					key: encodeJKey(l.ino, apfsTypeInode),
					val: encodeInodeVal(l.parentIno, l.ino, nowNS, 1, uint32(l.e.header.Uid), uint32(l.e.header.Gid), mode, l.name, nil),
				},
				apfsKV{
					key: encodeXattrKey(l.ino, apfsSymlinkXattr),
					val: encodeSymlinkXattrVal(l.e.header.Linkname),
				},
				apfsKV{
					key: encodeDirRecKey(l.parentIno, l.name),
					val: encodeDirRecVal(l.ino, nowNS, apfsDTLnk, 0),
				},
			)
		}

		for _, f := range regFiles {
			mode := apfsModeReg | uint16(f.entry.header.Mode&0o7777)
			primary := f.links[0]
			var dstream *apfsDStreamInfo
			if len(f.data) > 0 {
				dstream = &apfsDStreamInfo{
					size:        uint64(len(f.data)),
					allocedSize: f.allocBlocks * apfsBlockSize,
				}
				fsRecords = append(fsRecords,
					apfsKV{key: encodeJKey(f.ino, apfsTypeDStreamID), val: encodeU32(1)},
					apfsKV{
						key: encodeFileExtentKey(f.ino, 0),
						val: encodeFileExtentVal(f.allocBlocks*apfsBlockSize, f.physBlock),
					},
				)
			}
			fsRecords = append(fsRecords, apfsKV{
				key: encodeJKey(f.ino, apfsTypeInode),
				val: encodeInodeVal(primary.parentIno, f.ino, nowNS, int32(len(f.links)), uint32(f.entry.header.Uid), uint32(f.entry.header.Gid), mode, primary.name, dstream),
			})
			for _, lk := range f.links {
				fsRecords = append(fsRecords, apfsKV{
					key: encodeDirRecKey(lk.parentIno, lk.name),
					val: encodeDirRecVal(f.ino, nowNS, apfsDTReg, lk.siblingID),
				})
				if lk.siblingID != 0 {
					fsRecords = append(fsRecords,
						apfsKV{
							key: encodeSiblingKey(f.ino, lk.siblingID),
							val: encodeSiblingVal(lk.parentIno, lk.name),
						},
						apfsKV{
							key: encodeJKey(lk.siblingID, apfsTypeSiblingMap),
							val: encodeU64(f.ino),
						},
					)
				}
			}
		}

		slices.SortFunc(fsRecords, compareFSRecords)

		metaBegin := cursor
		nextContOID := uint64(apfsOIDFirstVirtual)
		allocBlock := func() uint64 {
			p := cursor
			cursor++
			return p
		}
		allocOID := func() uint64 {
			oid := nextContOID
			nextContOID++
			return oid
		}

		fsTree := buildBTree(fsRecords, apfsBTreeSpec{
			storage: apfsObjVirtual,
			subtype: apfsObjTypeFSTree,
			btFlags: apfsBTreeSeqInsert | apfsBTreeKVNonAligned,
		}, allocBlock, allocOID)

		extRefRecords := make([]apfsKV, len(extents))
		for i, ext := range extents {
			extRefRecords[i] = apfsKV{
				key: encodeJKey(ext.paddr, apfsTypeExtent),
				val: encodePhysExtentVal(ext.blocks, ext.owner, 1),
			}
		}
		extRefTree := buildBTree(extRefRecords, apfsBTreeSpec{
			storage: apfsObjPhysical,
			subtype: apfsObjTypeBlockRef,
			btFlags: apfsBTreeSeqInsert | apfsBTreePhysical | apfsBTreeKVNonAligned,
		}, allocBlock, nil)

		snapMetaPaddr := allocBlock()

		volOMapRecords := make([]apfsKV, len(fsTree.nodes))
		for i, node := range fsTree.nodes {
			volOMapRecords[i] = apfsKV{
				key: encodeOMapKey(node.oid, 1),
				val: encodeOMapVal(node.paddr),
			}
		}
		slices.SortFunc(volOMapRecords, compareOMapRecords)
		volOMapTree := buildBTree(volOMapRecords, apfsBTreeSpec{
			storage:      apfsObjPhysical,
			subtype:      apfsObjTypeOMap,
			btFlags:      apfsBTreeSeqInsert | apfsBTreePhysical,
			fixedKV:      true,
			fixedKeySize: 16,
			fixedValSize: 16,
		}, allocBlock, nil)
		volOMapPaddr := allocBlock()
		vsbPaddr := allocBlock()

		nxOMapRecords := []apfsKV{{
			key: encodeOMapKey(apfsOIDVolume, 1),
			val: encodeOMapVal(vsbPaddr),
		}}
		nxOMapTree := buildBTree(nxOMapRecords, apfsBTreeSpec{
			storage:      apfsObjPhysical,
			subtype:      apfsObjTypeOMap,
			btFlags:      apfsBTreeSeqInsert | apfsBTreePhysical,
			fixedKV:      true,
			fixedKeySize: 16,
			fixedValSize: 16,
		}, allocBlock, nil)
		nxOMapPaddr := allocBlock()

		allocRanges = append(allocRanges, [2]uint64{metaBegin, cursor})

		totalBlocks := max(alignUp(cursor, apfsPageBlocks), uint64(1024))
		allocBits := make([]uint64, (totalBlocks+63)/64)
		for _, r := range allocRanges {
			for b := r[0]; b < r[1]; b++ {
				allocBits[b>>6] |= 1 << (b & 63)
			}
		}

		return layout{
			totalBlocks:   totalBlocks,
			chunkCount:    chunkCount,
			cibCount:      cibCount,
			xpDescBlocks:  xpDescBlocks,
			xpDataBlocks:  xpDataBlocks,
			xpDescBase:    xpDescBase,
			xpDataBase:    xpDataBase,
			ipBMBase:      ipBMBase,
			ipBase:        ipBase,
			ipBlockCount:  ipBlockCount,
			metaStart:     metaStart,
			dataBlocks:    dataBlocks,
			extents:       extents,
			fsTree:        fsTree,
			extRefTree:    extRefTree,
			snapMetaPaddr: snapMetaPaddr,
			volOMapTree:   volOMapTree,
			volOMapPaddr:  volOMapPaddr,
			vsbPaddr:      vsbPaddr,
			nxOMapTree:    nxOMapTree,
			nxOMapPaddr:   nxOMapPaddr,
			nextContOID:   nextContOID,
			allocBits:     allocBits,
		}
	}

	chunkCount := uint32(1)
	xpDescBlocks := uint32(16)
	xpDataBlocks := uint32(128)
	var lo layout
	for range 8 {
		lo = buildLayout(chunkCount, xpDescBlocks, xpDataBlocks)
		needChunks := uint32((lo.totalBlocks + apfsBlocksPerChunk - 1) / apfsBlocksPerChunk)
		needDesc := uint32(16)
		if lo.totalBlocks >= 65536 {
			needDesc = 32
		}
		if needChunks == chunkCount && needDesc == xpDescBlocks {
			break
		}
		chunkCount = needChunks
		xpDescBlocks = needDesc
	}

	outFile, err := os.OpenFile(outputPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
	if err != nil {
		return "", err
	}
	err = outFile.Truncate(int64(lo.totalBlocks) * apfsBlockSize)
	if err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	writeBlock := func(paddr uint64, block []byte) error {
		_, err := outFile.WriteAt(block, int64(paddr)*apfsBlockSize)
		return err
	}

	for _, f := range smallFiles {
		if _, err := outFile.WriteAt(f.data, int64(f.physBlock)*apfsBlockSize); err != nil {
			return "", E.Errors(err, outFile.Close())
		}
	}
	for _, f := range alignedFiles {
		if _, err := outFile.WriteAt(f.data, int64(f.physBlock)*apfsBlockSize); err != nil {
			return "", E.Errors(err, outFile.Close())
		}
	}

	for _, nodes := range [][]apfsBTreeNode{lo.fsTree.nodes, lo.extRefTree.nodes, lo.volOMapTree.nodes, lo.nxOMapTree.nodes} {
		for _, n := range nodes {
			if err := writeBlock(n.paddr, n.page); err != nil {
				return "", E.Errors(err, outFile.Close())
			}
		}
	}

	if err := writeBlock(lo.snapMetaPaddr, makeEmptyBTree(
		lo.snapMetaPaddr, 1, apfsObjPhysical|apfsObjTypeBTree, apfsObjTypeSnapMeta,
		apfsBTNodeRoot|apfsBTNodeLeaf, apfsBTreeSeqInsert|apfsBTreePhysical|apfsBTreeKVNonAligned, 0, 0,
	)); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	if err := writeBlock(lo.volOMapPaddr, makeOMapBlock(lo.volOMapPaddr, 0, lo.volOMapTree.rootPaddr)); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	volAllocCount := lo.dataBlocks + uint64(len(lo.fsTree.nodes)) + uint64(len(lo.extRefTree.nodes)) +
		1 + uint64(len(lo.volOMapTree.nodes)) + 1
	if err := writeBlock(lo.vsbPaddr, makeVSBBlock(
		lo.volOMapPaddr, lo.fsTree.rootOID, lo.extRefTree.rootPaddr, lo.snapMetaPaddr,
		nextObjID, numFiles, numDirs, numSymlinks, volAllocCount, volUUID, nowNS,
	)); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	if err := writeBlock(lo.nxOMapPaddr, makeOMapBlock(lo.nxOMapPaddr, apfsOMapManual, lo.nxOMapTree.rootPaddr)); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	ipBM := make([]byte, apfsBlockSize)
	ipUsed := lo.cibCount + lo.chunkCount
	for i := range ipUsed {
		ipBM[i>>3] |= 1 << (i & 7)
	}
	if err := writeBlock(lo.ipBMBase, ipBM); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	var totalFree uint64
	chunkFree := make([]uint32, lo.chunkCount)
	for cidx := range lo.chunkCount {
		caddr := uint64(cidx) * apfsBlocksPerChunk
		cblks := uint32(min(lo.totalBlocks-caddr, uint64(apfsBlocksPerChunk)))
		bm := make([]byte, apfsBlockSize)
		var used uint32
		for b := range cblks {
			global := caddr + uint64(b)
			if (lo.allocBits[global>>6] & (1 << (global & 63))) != 0 {
				bm[b>>3] |= 1 << (b & 7)
				used++
			}
		}
		chunkFree[cidx] = cblks - used
		totalFree += uint64(chunkFree[cidx])
		if err := writeBlock(lo.ipBase+uint64(lo.cibCount)+uint64(cidx), bm); err != nil {
			return "", E.Errors(err, outFile.Close())
		}
	}

	for i := range lo.cibCount {
		cibPaddr := lo.ipBase + uint64(i)
		cib := make([]byte, apfsBlockSize)
		putObjHeader(cib, cibPaddr, 1, apfsObjPhysical|apfsObjTypeCIB, 0)
		binary.LittleEndian.PutUint32(cib[32:], i)
		firstC := i * apfsChunksPerCIB
		cnt := min(lo.chunkCount-firstC, apfsChunksPerCIB)
		binary.LittleEndian.PutUint32(cib[36:], cnt)
		for j := range cnt {
			cidx := firstC + j
			caddr := uint64(cidx) * apfsBlocksPerChunk
			cblks := uint32(min(lo.totalBlocks-caddr, uint64(apfsBlocksPerChunk)))
			off := 40 + int(j)*32
			binary.LittleEndian.PutUint64(cib[off:], 1)
			binary.LittleEndian.PutUint64(cib[off+8:], caddr)
			binary.LittleEndian.PutUint32(cib[off+16:], cblks)
			binary.LittleEndian.PutUint32(cib[off+20:], chunkFree[cidx])
			binary.LittleEndian.PutUint64(cib[off+24:], lo.ipBase+uint64(lo.cibCount)+uint64(cidx))
		}
		stampFletcher64(cib)
		if err := writeBlock(cibPaddr, cib); err != nil {
			return "", E.Errors(err, outFile.Close())
		}
	}

	sm := makeSpacemanBlock(lo.totalBlocks, lo.chunkCount, lo.cibCount, totalFree, lo.ipBMBase, lo.ipBase, lo.ipBlockCount)
	if err := writeBlock(lo.xpDataBase+0, sm); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	reaper := make([]byte, apfsBlockSize)
	putObjHeader(reaper, apfsOIDReaper, 1, apfsObjEphemeral|apfsObjTypeReaper, 0)
	binary.LittleEndian.PutUint64(reaper[32:], 1)
	binary.LittleEndian.PutUint32(reaper[64:], apfsNRBHMFlag)
	stampFletcher64(reaper)
	if err := writeBlock(lo.xpDataBase+1, reaper); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	for idx, oid := range []uint64{apfsOIDSFQIP, apfsOIDSFQMain} {
		sfq := makeEmptyBTree(
			oid, 1, apfsObjEphemeral|apfsObjTypeBTree, apfsObjTypeSFQ,
			apfsBTNodeRoot|apfsBTNodeLeaf|apfsBTNodeFixedKV,
			apfsBTreeSeqInsert|apfsBTreeAllowGhosts|apfsBTreeEphemeral, 16, 8,
		)
		if err := writeBlock(lo.xpDataBase+2+uint64(idx), sfq); err != nil {
			return "", E.Errors(err, outFile.Close())
		}
	}

	cpm := make([]byte, apfsBlockSize)
	putObjHeader(cpm, lo.xpDescBase, 1, apfsObjPhysical|apfsObjTypeCPM, 0)
	binary.LittleEndian.PutUint32(cpm[32:], apfsCPMLast)
	binary.LittleEndian.PutUint32(cpm[36:], 4)
	cpmEntries := [4]struct {
		typ     uint32
		subtype uint32
		oid     uint64
		paddr   uint64
	}{
		{apfsObjEphemeral | apfsObjTypeSpaceman, 0, apfsOIDSpaceman, lo.xpDataBase + 0},
		{apfsObjEphemeral | apfsObjTypeReaper, 0, apfsOIDReaper, lo.xpDataBase + 1},
		{apfsObjEphemeral | apfsObjTypeBTree, apfsObjTypeSFQ, apfsOIDSFQIP, lo.xpDataBase + 2},
		{apfsObjEphemeral | apfsObjTypeBTree, apfsObjTypeSFQ, apfsOIDSFQMain, lo.xpDataBase + 3},
	}
	for i, e := range cpmEntries {
		off := 40 + i*40
		binary.LittleEndian.PutUint32(cpm[off:], e.typ)
		binary.LittleEndian.PutUint32(cpm[off+4:], e.subtype)
		binary.LittleEndian.PutUint32(cpm[off+8:], apfsBlockSize)
		binary.LittleEndian.PutUint64(cpm[off+24:], e.oid)
		binary.LittleEndian.PutUint64(cpm[off+32:], e.paddr)
	}
	stampFletcher64(cpm)
	if err := writeBlock(lo.xpDescBase+0, cpm); err != nil {
		return "", E.Errors(err, outFile.Close())
	}

	nx := makeNXBlock(lo.totalBlocks, nxUUID, lo.nextContOID, lo.xpDescBlocks, lo.xpDataBlocks, lo.xpDescBase, lo.xpDataBase, lo.nxOMapPaddr)
	if err := writeBlock(lo.xpDescBase+1, nx); err != nil {
		return "", E.Errors(err, outFile.Close())
	}
	if err := writeBlock(0, nx); err != nil {
		return "", E.Errors(err, outFile.Close())
	}
	return digestHex, outFile.Close()
}

func alignUp(value uint64, align uint64) uint64 {
	return (value + align - 1) &^ (align - 1)
}

func isMachO(data []byte) bool {
	if len(data) < 4 {
		return false
	}
	switch binary.LittleEndian.Uint32(data[:4]) {
	case 0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca:
		return true
	}
	return false
}

func deriveUUID(domain string, digest [32]byte) [16]byte {
	hash := sha256.New()
	hash.Write([]byte(domain))
	hash.Write(digest[:])
	var uuid [16]byte
	copy(uuid[:], hash.Sum(nil)[:16])
	uuid[6] = (uuid[6] & 0x0f) | 0x50
	uuid[8] = (uuid[8] & 0x3f) | 0x80
	return uuid
}

func validateAPFSName(name string) error {
	if len(name) == 0 || len(name) > 255 {
		return E.New("invalid filename length: ", name)
	}
	for i := range len(name) {
		if name[i] >= 0x80 || name[i] == 0 {
			return E.New("non-ASCII filename unsupported by APFS packer: ", name)
		}
	}
	return nil
}

// APFS hashes UTF-32LE case-folded codepoints with Castagnoli CRC32C seeded to 0xFFFFFFFF without final inversion.
func apfsNameHash(name string) uint32 {
	buf := make([]byte, len(name)*4)
	for i := range len(name) {
		c := name[i]
		if c >= 'A' && c <= 'Z' {
			c |= 0x20
		}
		buf[i*4] = c
	}
	return (^crc32.Update(0, apfsCRC32CTable, buf)) & 0x3FFFFF
}

func fletcherMod(x uint64) uint64 {
	x = (x & 0xFFFFFFFF) + (x >> 32)
	x = (x & 0xFFFFFFFF) + (x >> 32)
	if x == 0xFFFFFFFF {
		return 0
	}
	return x
}

func stampFletcher64(block []byte) {
	var sum1, sum2 uint64
	for off := 8; off < len(block); off += 4 {
		sum1 = fletcherMod(sum1 + uint64(binary.LittleEndian.Uint32(block[off:])))
		sum2 = fletcherMod(sum2 + sum1)
	}
	c1 := 0xFFFFFFFF - fletcherMod(sum1+sum2)
	c2 := 0xFFFFFFFF - fletcherMod(sum1+c1)
	binary.LittleEndian.PutUint64(block[0:], (c2<<32)|c1)
}

func putObjHeader(block []byte, oid uint64, xid uint64, objType uint32, subtype uint32) {
	binary.LittleEndian.PutUint64(block[8:], oid)
	binary.LittleEndian.PutUint64(block[16:], xid)
	binary.LittleEndian.PutUint32(block[24:], objType)
	binary.LittleEndian.PutUint32(block[28:], subtype)
}

func makeJKey(oid uint64, jtype uint32) uint64 {
	return (oid & 0x0FFFFFFFFFFFFFFF) | (uint64(jtype) << 60)
}

func encodeJKey(oid uint64, jtype uint32) []byte {
	return encodeU64(makeJKey(oid, jtype))
}

func encodeU32(v uint32) []byte {
	b := make([]byte, 4)
	binary.LittleEndian.PutUint32(b, v)
	return b
}

func encodeU64(v uint64) []byte {
	b := make([]byte, 8)
	binary.LittleEndian.PutUint64(b, v)
	return b
}

func encodeDirRecKey(dirIno uint64, name string) []byte {
	key := make([]byte, 12+len(name)+1)
	binary.LittleEndian.PutUint64(key[0:], makeJKey(dirIno, apfsTypeDirRec))
	hash := apfsNameHash(name)
	nlh := uint32((len(name)+1)&0x3FF) | (hash << 10)
	binary.LittleEndian.PutUint32(key[8:], nlh)
	copy(key[12:], name)
	return key
}

func encodeDirRecVal(fileID uint64, dateAdded uint64, dtype uint16, siblingID uint64) []byte {
	if siblingID == 0 {
		val := make([]byte, 18)
		binary.LittleEndian.PutUint64(val[0:], fileID)
		binary.LittleEndian.PutUint64(val[8:], dateAdded)
		binary.LittleEndian.PutUint16(val[16:], dtype)
		return val
	}
	val := make([]byte, 18+4+4+8)
	binary.LittleEndian.PutUint64(val[0:], fileID)
	binary.LittleEndian.PutUint64(val[8:], dateAdded)
	binary.LittleEndian.PutUint16(val[16:], dtype)
	binary.LittleEndian.PutUint16(val[18:], 1)
	binary.LittleEndian.PutUint16(val[20:], 8)
	val[22] = apfsDRecExtSiblingID
	val[23] = apfsXFDoNotCopy
	binary.LittleEndian.PutUint16(val[24:], 8)
	binary.LittleEndian.PutUint64(val[26:], siblingID)
	return val
}

type apfsDStreamInfo struct {
	size        uint64
	allocedSize uint64
}

func encodeInodeVal(parentID uint64, ino uint64, now uint64, nlinkOrChildren int32, uid uint32, gid uint32, mode uint16, name string, dstream *apfsDStreamInfo) []byte {
	nameLen := len(name) + 1
	nameAligned := (nameLen + 7) &^ 7
	numExts := uint16(1)
	usedData := uint16(nameAligned)
	if dstream != nil {
		numExts = 2
		usedData += 40
	}
	val := make([]byte, 92+4+int(numExts)*4+int(usedData))
	binary.LittleEndian.PutUint64(val[0:], parentID)
	binary.LittleEndian.PutUint64(val[8:], ino)
	binary.LittleEndian.PutUint64(val[16:], now)
	binary.LittleEndian.PutUint64(val[24:], now)
	binary.LittleEndian.PutUint64(val[32:], now)
	binary.LittleEndian.PutUint64(val[40:], now)
	binary.LittleEndian.PutUint64(val[48:], apfsInodeNoRsrcFork)
	binary.LittleEndian.PutUint32(val[56:], uint32(nlinkOrChildren))
	binary.LittleEndian.PutUint32(val[72:], uid)
	binary.LittleEndian.PutUint32(val[76:], gid)
	binary.LittleEndian.PutUint16(val[80:], mode)

	pos := 92
	binary.LittleEndian.PutUint16(val[pos:], numExts)
	binary.LittleEndian.PutUint16(val[pos+2:], usedData)
	pos += 4

	val[pos] = apfsInoExtName
	val[pos+1] = apfsXFDoNotCopy
	binary.LittleEndian.PutUint16(val[pos+2:], uint16(nameLen))
	pos += 4
	if dstream != nil {
		val[pos] = apfsInoExtDStream
		val[pos+1] = apfsXFUserField
		binary.LittleEndian.PutUint16(val[pos+2:], 40)
		pos += 4
	}

	copy(val[pos:], name)
	pos += nameAligned
	if dstream != nil {
		binary.LittleEndian.PutUint64(val[pos:], dstream.size)
		binary.LittleEndian.PutUint64(val[pos+8:], dstream.allocedSize)
		binary.LittleEndian.PutUint64(val[pos+24:], dstream.size)
	}
	return val
}

func encodeXattrKey(ino uint64, name string) []byte {
	key := make([]byte, 10+len(name)+1)
	binary.LittleEndian.PutUint64(key[0:], makeJKey(ino, apfsTypeXattr))
	binary.LittleEndian.PutUint16(key[8:], uint16(len(name)+1))
	copy(key[10:], name)
	return key
}

func encodeSymlinkXattrVal(target string) []byte {
	val := make([]byte, 4+len(target)+1)
	binary.LittleEndian.PutUint16(val[0:], apfsXattrEmbedded|apfsXattrFSOwned)
	binary.LittleEndian.PutUint16(val[2:], uint16(len(target)+1))
	copy(val[4:], target)
	return val
}

func encodeFileExtentKey(ino uint64, logicalAddr uint64) []byte {
	key := make([]byte, 16)
	binary.LittleEndian.PutUint64(key[0:], makeJKey(ino, apfsTypeFileExtent))
	binary.LittleEndian.PutUint64(key[8:], logicalAddr)
	return key
}

func encodeFileExtentVal(lengthBytes uint64, physBlock uint64) []byte {
	val := make([]byte, 24)
	binary.LittleEndian.PutUint64(val[0:], lengthBytes&0x00FFFFFFFFFFFFFF)
	binary.LittleEndian.PutUint64(val[8:], physBlock)
	return val
}

func encodePhysExtentVal(blocks uint64, owner uint64, refcnt int32) []byte {
	val := make([]byte, 20)
	binary.LittleEndian.PutUint64(val[0:], (blocks&0x0FFFFFFFFFFFFFFF)|(uint64(apfsKindNew)<<60))
	binary.LittleEndian.PutUint64(val[8:], owner)
	binary.LittleEndian.PutUint32(val[16:], uint32(refcnt))
	return val
}

func encodeSiblingKey(ino uint64, siblingID uint64) []byte {
	key := make([]byte, 16)
	binary.LittleEndian.PutUint64(key[0:], makeJKey(ino, apfsTypeSiblingLink))
	binary.LittleEndian.PutUint64(key[8:], siblingID)
	return key
}

func encodeSiblingVal(parentIno uint64, name string) []byte {
	val := make([]byte, 10+len(name)+1)
	binary.LittleEndian.PutUint64(val[0:], parentIno)
	binary.LittleEndian.PutUint16(val[8:], uint16(len(name)+1))
	copy(val[10:], name)
	return val
}

func encodeOMapKey(oid uint64, xid uint64) []byte {
	key := make([]byte, 16)
	binary.LittleEndian.PutUint64(key[0:], oid)
	binary.LittleEndian.PutUint64(key[8:], xid)
	return key
}

func encodeOMapVal(paddr uint64) []byte {
	val := make([]byte, 16)
	binary.LittleEndian.PutUint32(val[4:], apfsBlockSize)
	binary.LittleEndian.PutUint64(val[8:], paddr)
	return val
}

func compareFSRecords(a apfsKV, b apfsKV) int {
	ha := binary.LittleEndian.Uint64(a.key[0:])
	hb := binary.LittleEndian.Uint64(b.key[0:])
	if c := cmp.Compare(ha&0x0FFFFFFFFFFFFFFF, hb&0x0FFFFFFFFFFFFFFF); c != 0 {
		return c
	}
	ta, tb := uint32(ha>>60), uint32(hb>>60)
	if c := cmp.Compare(ta, tb); c != 0 {
		return c
	}
	switch ta {
	case apfsTypeDirRec:
		nlha := binary.LittleEndian.Uint32(a.key[8:])
		nlhb := binary.LittleEndian.Uint32(b.key[8:])
		if c := cmp.Compare(nlha>>10, nlhb>>10); c != 0 {
			return c
		}
		return bytes.Compare(bytes.TrimSuffix(a.key[12:], []byte{0}), bytes.TrimSuffix(b.key[12:], []byte{0}))
	case apfsTypeXattr:
		return bytes.Compare(bytes.TrimSuffix(a.key[10:], []byte{0}), bytes.TrimSuffix(b.key[10:], []byte{0}))
	case apfsTypeSiblingLink, apfsTypeFileExtent:
		return cmp.Compare(binary.LittleEndian.Uint64(a.key[8:]), binary.LittleEndian.Uint64(b.key[8:]))
	default:
		return 0
	}
}

func compareOMapRecords(a apfsKV, b apfsKV) int {
	if c := cmp.Compare(binary.LittleEndian.Uint64(a.key[0:]), binary.LittleEndian.Uint64(b.key[0:])); c != 0 {
		return c
	}
	return cmp.Compare(binary.LittleEndian.Uint64(a.key[8:]), binary.LittleEndian.Uint64(b.key[8:]))
}

func buildBTree(records []apfsKV, spec apfsBTreeSpec, allocBlock func() uint64, allocOID func() uint64) apfsBTreeResult {
	var maxKey, maxVal uint32
	for _, r := range records {
		maxKey = max(maxKey, uint32(len(r.key)))
		maxVal = max(maxVal, uint32(len(r.val)))
	}
	if spec.fixedKV {
		maxKey = spec.fixedKeySize
		maxVal = spec.fixedValSize
	}
	if len(records) == 0 {
		paddr := allocBlock()
		oid := paddr
		if allocOID != nil {
			oid = allocOID()
		}
		flags := uint16(apfsBTNodeRoot | apfsBTNodeLeaf)
		if spec.fixedKV {
			flags |= apfsBTNodeFixedKV
		}
		page := makeEmptyBTree(oid, 1, spec.storage|apfsObjTypeBTree, spec.subtype, flags, spec.btFlags, spec.fixedKeySize, spec.fixedValSize)
		return apfsBTreeResult{
			rootOID:   oid,
			rootPaddr: paddr,
			nodes:     []apfsBTreeNode{{oid: oid, paddr: paddr, page: page}},
		}
	}

	var allNodes []apfsBTreeNode
	level := uint16(0)
	current := records
	for {
		groups := partitionBTreeLevel(current, spec, level == 0)
		isRootLevel := len(groups) == 1
		var parents []apfsKV
		for _, g := range groups {
			paddr := allocBlock()
			oid := paddr
			if allocOID != nil {
				oid = allocOID()
			}
			var info *apfsBTreeInfo
			if isRootLevel {
				info = &apfsBTreeInfo{
					btFlags:    spec.btFlags,
					keySize:    spec.fixedKeySize,
					valSize:    spec.fixedValSize,
					longestKey: maxKey,
					longestVal: maxVal,
					keyCount:   uint64(len(records)),
					nodeCount:  uint64(len(allNodes) + 1),
				}
			}
			page := encodeBTreeNode(oid, paddr, spec, level, isRootLevel, g, info)
			allNodes = append(allNodes, apfsBTreeNode{oid: oid, paddr: paddr, page: page})
			if !isRootLevel {
				childRef := paddr
				if allocOID != nil {
					childRef = oid
				}
				parents = append(parents, apfsKV{key: g[0].key, val: encodeU64(childRef)})
			}
		}
		if isRootLevel {
			root := allNodes[len(allNodes)-1]
			return apfsBTreeResult{rootOID: root.oid, rootPaddr: root.paddr, nodes: allNodes}
		}
		current = parents
		level++
	}
}

type apfsBTreeInfo struct {
	btFlags    uint32
	keySize    uint32
	valSize    uint32
	longestKey uint32
	longestVal uint32
	keyCount   uint64
	nodeCount  uint64
}

func fixedTOCLen(vbase uint32, ksz uint32, vsz uint32) (tocLen uint32, maxKeys uint32) {
	avail := vbase - apfsBTreeHeaderSize
	maxKeys = avail / (4 + ksz + vsz)
	for maxKeys > 0 {
		tocLen = max(uint32(64), (maxKeys*4+63)&^63)
		if apfsBTreeHeaderSize+tocLen+maxKeys*(ksz+vsz) <= vbase {
			return tocLen, min(maxKeys, apfsMaxKeysPerNode)
		}
		maxKeys--
	}
	return 64, 0
}

func partitionBTreeLevel(entries []apfsKV, spec apfsBTreeSpec, isLeaf bool) [][]apfsKV {
	if fitsInNode(entries, spec, isLeaf, true) {
		return [][]apfsKV{entries}
	}
	var groups [][]apfsKV
	start := 0
	for start < len(entries) {
		end := start
		for end < len(entries) && fitsInNode(entries[start:end+1], spec, isLeaf, false) {
			end++
		}
		groups = append(groups, entries[start:end])
		start = end
	}
	return groups
}

func fitsInNode(entries []apfsKV, spec apfsBTreeSpec, isLeaf bool, isRoot bool) bool {
	if len(entries) > apfsMaxKeysPerNode {
		return false
	}
	vbase := uint32(apfsBlockSize)
	if isRoot {
		vbase -= apfsBTreeInfoSize
	}
	if spec.fixedKV {
		vsz := uint32(8)
		if isLeaf {
			vsz = spec.fixedValSize
		}
		_, maxKeys := fixedTOCLen(vbase, spec.fixedKeySize, vsz)
		return uint32(len(entries)) <= maxKeys
	}
	var ktot, vtot uint32
	for _, e := range entries {
		ktot += uint32(len(e.key))
		vtot += uint32(len(e.val))
	}
	tocLen := max(uint32(64), (uint32(len(entries))*8+7)&^7)
	return apfsBTreeHeaderSize+tocLen+ktot+vtot <= vbase
}

func encodeBTreeNode(oid uint64, _ uint64, spec apfsBTreeSpec, level uint16, isRoot bool, entries []apfsKV, info *apfsBTreeInfo) []byte {
	page := make([]byte, apfsBlockSize)
	objType := spec.storage | apfsObjTypeBTreeNode
	if isRoot {
		objType = spec.storage | apfsObjTypeBTree
	}
	putObjHeader(page, oid, 1, objType, spec.subtype)

	var flags uint16
	if isRoot {
		flags |= apfsBTNodeRoot
	}
	if level == 0 {
		flags |= apfsBTNodeLeaf
	}
	if spec.fixedKV {
		flags |= apfsBTNodeFixedKV
	}
	binary.LittleEndian.PutUint16(page[32:], flags)
	binary.LittleEndian.PutUint16(page[34:], level)
	binary.LittleEndian.PutUint32(page[36:], uint32(len(entries)))

	vbase := uint32(apfsBlockSize)
	if isRoot {
		vbase -= apfsBTreeInfoSize
	}
	var tocLen uint32
	if spec.fixedKV {
		vsz := uint32(8)
		if level == 0 {
			vsz = spec.fixedValSize
		}
		tocLen, _ = fixedTOCLen(vbase, spec.fixedKeySize, vsz)
	} else {
		tocLen = max(uint32(64), (uint32(len(entries))*8+7)&^7)
	}
	binary.LittleEndian.PutUint16(page[40:], 0)
	binary.LittleEndian.PutUint16(page[42:], uint16(tocLen))

	kbase := apfsBTreeHeaderSize + tocLen
	var kcur, vcur uint32
	for i, e := range entries {
		copy(page[kbase+kcur:], e.key)
		vcur += uint32(len(e.val))
		copy(page[vbase-vcur:], e.val)
		if spec.fixedKV {
			off := apfsBTreeHeaderSize + i*4
			binary.LittleEndian.PutUint16(page[off:], uint16(kcur))
			binary.LittleEndian.PutUint16(page[off+2:], uint16(vcur))
		} else {
			off := apfsBTreeHeaderSize + i*8
			binary.LittleEndian.PutUint16(page[off:], uint16(kcur))
			binary.LittleEndian.PutUint16(page[off+2:], uint16(len(e.key)))
			binary.LittleEndian.PutUint16(page[off+4:], uint16(vcur))
			binary.LittleEndian.PutUint16(page[off+6:], uint16(len(e.val)))
		}
		kcur += uint32(len(e.key))
	}

	binary.LittleEndian.PutUint16(page[44:], uint16(kcur))
	binary.LittleEndian.PutUint16(page[46:], uint16((vbase-vcur)-(kbase+kcur)))
	binary.LittleEndian.PutUint16(page[48:], apfsBTOffsetInvalid)
	binary.LittleEndian.PutUint16(page[52:], apfsBTOffsetInvalid)

	if info != nil {
		binary.LittleEndian.PutUint32(page[vbase:], info.btFlags)
		binary.LittleEndian.PutUint32(page[vbase+4:], apfsBlockSize)
		binary.LittleEndian.PutUint32(page[vbase+8:], info.keySize)
		binary.LittleEndian.PutUint32(page[vbase+12:], info.valSize)
		binary.LittleEndian.PutUint32(page[vbase+16:], info.longestKey)
		binary.LittleEndian.PutUint32(page[vbase+20:], info.longestVal)
		binary.LittleEndian.PutUint64(page[vbase+24:], info.keyCount)
		binary.LittleEndian.PutUint64(page[vbase+32:], info.nodeCount)
	}
	stampFletcher64(page)
	return page
}

func makeEmptyBTree(oid uint64, xid uint64, objType uint32, subtype uint32, nodeFlags uint16, btFlags uint32, ksz uint32, vsz uint32) []byte {
	page := make([]byte, apfsBlockSize)
	putObjHeader(page, oid, xid, objType, subtype)
	binary.LittleEndian.PutUint16(page[32:], nodeFlags)
	vbase := uint32(apfsBlockSize - apfsBTreeInfoSize)
	tocLen := uint32(64)
	if nodeFlags&apfsBTNodeFixedKV != 0 {
		tocLen, _ = fixedTOCLen(vbase, ksz, vsz)
	}
	binary.LittleEndian.PutUint16(page[40:], 0)
	binary.LittleEndian.PutUint16(page[42:], uint16(tocLen))
	binary.LittleEndian.PutUint16(page[44:], 0)
	binary.LittleEndian.PutUint16(page[46:], uint16(vbase-apfsBTreeHeaderSize-tocLen))
	binary.LittleEndian.PutUint16(page[48:], apfsBTOffsetInvalid)
	binary.LittleEndian.PutUint16(page[52:], apfsBTOffsetInvalid)
	binary.LittleEndian.PutUint32(page[vbase:], btFlags)
	binary.LittleEndian.PutUint32(page[vbase+4:], apfsBlockSize)
	binary.LittleEndian.PutUint32(page[vbase+8:], ksz)
	binary.LittleEndian.PutUint32(page[vbase+12:], vsz)
	binary.LittleEndian.PutUint32(page[vbase+16:], ksz)
	binary.LittleEndian.PutUint32(page[vbase+20:], vsz)
	binary.LittleEndian.PutUint64(page[vbase+24:], 0)
	binary.LittleEndian.PutUint64(page[vbase+32:], 1)
	stampFletcher64(page)
	return page
}

func makeOMapBlock(paddr uint64, flags uint32, treePaddr uint64) []byte {
	block := make([]byte, apfsBlockSize)
	putObjHeader(block, paddr, 1, apfsObjPhysical|apfsObjTypeOMap, 0)
	binary.LittleEndian.PutUint32(block[32:], flags)
	binary.LittleEndian.PutUint32(block[40:], apfsObjPhysical|apfsObjTypeBTree)
	binary.LittleEndian.PutUint32(block[44:], apfsObjPhysical|apfsObjTypeBTree)
	binary.LittleEndian.PutUint64(block[48:], treePaddr)
	stampFletcher64(block)
	return block
}

func makeVSBBlock(
	volOMapPaddr uint64, fsRootOID uint64, extRefPaddr uint64, snapMetaPaddr uint64,
	nextObjID uint64, numFiles uint64, numDirs uint64, numSymlinks uint64,
	volAllocCount uint64, volUUID [16]byte, nowNS uint64,
) []byte {
	block := make([]byte, apfsBlockSize)
	putObjHeader(block, apfsOIDVolume, 1, apfsObjVirtual|apfsObjTypeFS, 0)
	binary.LittleEndian.PutUint32(block[32:], apfsVolMagic)
	binary.LittleEndian.PutUint64(block[40:], apfsFeatHardlinkMap)
	binary.LittleEndian.PutUint64(block[56:], apfsIncompatCaseInsen)
	binary.LittleEndian.PutUint64(block[88:], volAllocCount)
	binary.LittleEndian.PutUint32(block[116:], apfsObjVirtual|apfsObjTypeBTree)
	binary.LittleEndian.PutUint32(block[120:], apfsObjPhysical|apfsObjTypeBTree)
	binary.LittleEndian.PutUint32(block[124:], apfsObjPhysical|apfsObjTypeBTree)
	binary.LittleEndian.PutUint64(block[128:], volOMapPaddr)
	binary.LittleEndian.PutUint64(block[136:], fsRootOID)
	binary.LittleEndian.PutUint64(block[144:], extRefPaddr)
	binary.LittleEndian.PutUint64(block[152:], snapMetaPaddr)
	binary.LittleEndian.PutUint64(block[176:], nextObjID)
	binary.LittleEndian.PutUint64(block[184:], numFiles)
	binary.LittleEndian.PutUint64(block[192:], numDirs)
	binary.LittleEndian.PutUint64(block[200:], numSymlinks)
	binary.LittleEndian.PutUint64(block[224:], volAllocCount)
	copy(block[240:256], volUUID[:])
	binary.LittleEndian.PutUint64(block[256:], nowNS)
	binary.LittleEndian.PutUint64(block[264:], apfsFSUnencrypted)
	copy(block[272:304], "swipterm-darwin-system")
	binary.LittleEndian.PutUint64(block[304:], nowNS)
	binary.LittleEndian.PutUint64(block[312:], 1)
	copy(block[704:960], "System")
	binary.LittleEndian.PutUint32(block[960:], 3)
	stampFletcher64(block)
	return block
}

// Apple spaceman_sanity_check requires these exact node limits derived from 142 entries per 4 KiB SFQ leaf.
func sfqIPNodeLimit(ipBlockCount uint32) uint16 {
	limit := (ipBlockCount + 1135) / 1136
	if limit == 2 {
		return 3
	}
	return uint16(limit)
}

func sfqMainNodeLimit(totalBlocks uint64) uint16 {
	if totalBlocks >= 1048576 {
		return 512
	}
	if totalBlocks >= 262144 {
		return uint16((totalBlocks + 2271) / 2272)
	}
	if totalBlocks > 4096 {
		return max(uint16(3), uint16((totalBlocks+4543)/4544))
	}
	return 1
}

func makeSpacemanBlock(
	totalBlocks uint64, chunkCount uint32, cibCount uint32, totalFree uint64,
	ipBMBase uint64, ipBase uint64, ipBlockCount uint32,
) []byte {
	block := make([]byte, apfsBlockSize)
	putObjHeader(block, apfsOIDSpaceman, 1, apfsObjEphemeral|apfsObjTypeSpaceman, 0)
	binary.LittleEndian.PutUint32(block[32:], apfsBlockSize)
	binary.LittleEndian.PutUint32(block[36:], apfsBlocksPerChunk)
	binary.LittleEndian.PutUint32(block[40:], apfsChunksPerCIB)
	binary.LittleEndian.PutUint32(block[44:], apfsCIBsPerCAB)

	xidOff := uint32(apfsSpacemanStructSz)
	bmOff := xidOff + 8
	fnextOff := bmOff + 8
	mainAddrOff := fnextOff + apfsIPBMTxMult*2
	tier2AddrOff := mainAddrOff + cibCount*8

	binary.LittleEndian.PutUint64(block[48:], totalBlocks)
	binary.LittleEndian.PutUint64(block[56:], uint64(chunkCount))
	binary.LittleEndian.PutUint32(block[64:], cibCount)
	binary.LittleEndian.PutUint64(block[72:], totalFree)
	binary.LittleEndian.PutUint32(block[80:], mainAddrOff)
	binary.LittleEndian.PutUint32(block[128:], tier2AddrOff)

	binary.LittleEndian.PutUint32(block[144:], apfsSMFlagVersioned)
	binary.LittleEndian.PutUint32(block[148:], apfsIPBMTxMult)
	binary.LittleEndian.PutUint64(block[152:], uint64(ipBlockCount))
	binary.LittleEndian.PutUint32(block[160:], 1)
	binary.LittleEndian.PutUint32(block[164:], apfsIPBMTxMult)
	binary.LittleEndian.PutUint64(block[168:], ipBMBase)
	binary.LittleEndian.PutUint64(block[176:], ipBase)

	binary.LittleEndian.PutUint64(block[208:], apfsOIDSFQIP)
	binary.LittleEndian.PutUint16(block[224:], sfqIPNodeLimit(ipBlockCount))
	binary.LittleEndian.PutUint64(block[248:], apfsOIDSFQMain)
	binary.LittleEndian.PutUint16(block[264:], sfqMainNodeLimit(totalBlocks))

	binary.LittleEndian.PutUint16(block[320:], 1)
	binary.LittleEndian.PutUint16(block[322:], apfsIPBMTxMult-1)
	binary.LittleEndian.PutUint32(block[324:], xidOff)
	binary.LittleEndian.PutUint32(block[328:], bmOff)
	binary.LittleEndian.PutUint32(block[332:], fnextOff)
	binary.LittleEndian.PutUint32(block[336:], 1)
	binary.LittleEndian.PutUint32(block[340:], apfsSpacemanStructSz)

	binary.LittleEndian.PutUint64(block[xidOff:], 1)
	binary.LittleEndian.PutUint16(block[fnextOff:], apfsBTOffsetInvalid)
	for i := uint16(1); i < apfsIPBMTxMult-1; i++ {
		binary.LittleEndian.PutUint16(block[fnextOff+uint32(i)*2:], i+1)
	}
	binary.LittleEndian.PutUint16(block[fnextOff+(apfsIPBMTxMult-1)*2:], apfsBTOffsetInvalid)
	for i := range cibCount {
		binary.LittleEndian.PutUint64(block[mainAddrOff+i*8:], ipBase+uint64(i))
	}
	stampFletcher64(block)
	return block
}

func makeNXBlock(
	totalBlocks uint64, nxUUID [16]byte, nextOID uint64,
	xpDescBlocks uint32, xpDataBlocks uint32, xpDescBase uint64, xpDataBase uint64, nxOMapPaddr uint64,
) []byte {
	block := make([]byte, apfsBlockSize)
	putObjHeader(block, apfsOIDNXSuperblock, 1, apfsObjEphemeral|apfsObjTypeNXSB, 0)
	binary.LittleEndian.PutUint32(block[32:], apfsNXMagic)
	binary.LittleEndian.PutUint32(block[36:], apfsBlockSize)
	binary.LittleEndian.PutUint64(block[40:], totalBlocks)
	binary.LittleEndian.PutUint64(block[64:], apfsNXIncompatV2)
	copy(block[72:88], nxUUID[:])
	binary.LittleEndian.PutUint64(block[88:], nextOID)
	binary.LittleEndian.PutUint64(block[96:], 2)
	binary.LittleEndian.PutUint32(block[104:], xpDescBlocks)
	binary.LittleEndian.PutUint32(block[108:], xpDataBlocks)
	binary.LittleEndian.PutUint64(block[112:], xpDescBase)
	binary.LittleEndian.PutUint64(block[120:], xpDataBase)
	binary.LittleEndian.PutUint32(block[128:], 2)
	binary.LittleEndian.PutUint32(block[132:], 4)
	binary.LittleEndian.PutUint32(block[136:], 0)
	binary.LittleEndian.PutUint32(block[140:], 2)
	binary.LittleEndian.PutUint32(block[144:], 0)
	binary.LittleEndian.PutUint32(block[148:], 4)
	binary.LittleEndian.PutUint64(block[152:], apfsOIDSpaceman)
	binary.LittleEndian.PutUint64(block[160:], nxOMapPaddr)
	binary.LittleEndian.PutUint64(block[168:], apfsOIDReaper)
	binary.LittleEndian.PutUint32(block[180:], 1)
	binary.LittleEndian.PutUint64(block[184:], apfsOIDVolume)
	binary.LittleEndian.PutUint64(block[1312:], 0x0000000300040001)
	stampFletcher64(block)
	return block
}
