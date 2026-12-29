package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

var (
	xnuSource          = appleSource("xnu-12377.121.6")
	securitySource     = forkSource("Security")
	libcSource         = appleSource("Libc-1752.120.2")
	libplatformSource  = appleSource("libplatform-375.120.2")
	commonCryptoSource = appleSource("CommonCrypto-600035")
	libinfoSource      = appleSource("Libinfo-600")
	libutilSource      = appleSource("libutil-73")
	libmdSource        = appleSource("libmd-7")
	launchdSource      = appleSource("launchd-842.92.1")
	libxoSource        = archiveSource("libxo-1.4.0", "https://github.com/Juniper/libxo/releases/download/1.4.0/libxo-1.4.0.tar.gz", "aa842d9374bc0c640d9526abdeb6f1dc75c1a14e892eafd3c9e0ee2e8dfc1c43")
	xzSource           = archiveSource("xz-5.8.5", "https://github.com/tukaani-project/xz/releases/download/v5.8.5/xz-5.8.5.tar.gz", "7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789")
)

var headerSources = []source{
	xnuSource, securitySource, libcSource, libplatformSource, commonCryptoSource, libinfoSource,
	libutilSource, libmdSource, launchdSource, libxoSource, xzSource,
}

var xnuUnifdef = []string{
	"-UMACH_KERNEL_PRIVATE", "-UBSD_KERNEL_PRIVATE", "-UIOKIT_KERNEL_PRIVATE", "-ULIBKERN_KERNEL_PRIVATE",
	"-ULIBSA_KERNEL_PRIVATE", "-UPEXPERT_KERNEL_PRIVATE", "-UXNU_KERNEL_PRIVATE", "-DMODULES_SUPPORTED",
	"-UKERNEL_PRIVATE", "-UKERNEL", "-DPRIVATE", "-UDRIVERKIT", "-UEXCLAVEKIT", "-UEXCLAVECORE",
	"-U_OPEN_SOURCE_", "-U__OPEN_SOURCE__",
}

type header struct {
	source source
	path   string
	target string
}

var headers = []header{
	{libutilSource, "libutil.h", "libutil.h"},
	{libutilSource, "mntopts.h", "mntopts.h"},
	{xzSource, "src/liblzma/api/lzma.h", "lzma.h"},
	{xzSource, "src/liblzma/api/lzma", "lzma"},
	{libxoSource, "libxo/xo.h", "libxo/xo.h"},
	{libmdSource, "libmd/*.h", ""},
	{libmdSource, "include/*.h", ""},
	{commonCryptoSource, "include/Private/CommonDigestSPI.h", "CommonCrypto/CommonDigestSPI.h"},
	{libcSource, "os/assumes.h", "os/assumes.h"},
	{libcSource, "nls/FreeBSD/msgcat.h", "msgcat.h"},
	{libinfoSource, "membership.subproj/membershipPriv.h", "membershipPriv.h"},
	{libinfoSource, "lookup.subproj/si_compare.h", "si_compare.h"},
	{launchdSource, "liblaunch/vproc_priv.h", "vproc_priv.h"},
	{securitySource, "OSX/libsecurity_codesigning/lib/CSCommonPriv.h", "Security/CSCommonPriv.h"},
	{securitySource, "OSX/libsecurity_codesigning/lib/SecCodePriv.h", "Security/SecCodePriv.h"},
	{securitySource, "OSX/libsecurity_codesigning/lib/SecCodeSigner.h", "Security/SecCodeSigner.h"},
	{securitySource, "OSX/libsecurity_codesigning/lib/SecRequirementPriv.h", "Security/SecRequirementPriv.h"},
	{securitySource, "OSX/libsecurity_codesigning/lib/SecStaticCodePriv.h", "Security/SecStaticCodePriv.h"},
	{xnuSource, "libkern/os/base_private.h", "os/base_private.h"},
	{xnuSource, "osfmk/kern/cs_blobs.h", "kern/cs_blobs.h"},
	{xnuSource, "bsd/sys/fsctl.h", "System/sys/fsctl.h"},
	{xnuSource, "bsd/sys/persona.h", "System/sys/persona.h"},
	{xnuSource, "bsd/sys/proc.h", "System/sys/proc.h"},
	{xnuSource, "bsd/sys/codesign.h", "System/sys/codesign.h"},
	{xnuSource, "bsd/sys/proc_uuid_policy.h", "System/sys/proc_uuid_policy.h"},
}

func (b *builder) installHeaders() error {
	err := os.RemoveAll(b.headers)
	if err != nil {
		return err
	}
	for _, h := range headers {
		directory, err := b.sourcePath(h.source)
		if err != nil {
			return err
		}
		files := []string{filepath.Join(directory, h.path)}
		target := filepath.Join(b.headers, h.target)
		if strings.Contains(h.path, "*") {
			files, err = filepath.Glob(files[0])
			if err != nil {
				return err
			}
		}
		for _, file := range files {
			destination := target
			if strings.Contains(h.path, "*") {
				destination = filepath.Join(target, filepath.Base(file))
			}
			err = os.MkdirAll(filepath.Dir(destination), 0o755)
			if err != nil {
				return err
			}
			if h.source.name == xnuSource.name {
				err = unifdef(file, destination)
			} else {
				err = tool.Run(exec.Command("cp", "-R", file, destination))
			}
			if err != nil {
				return err
			}
		}
	}
	err = tool.CopyFile(b.system("packages/libsysmon/sysmon.h"), filepath.Join(b.headers, "sysmon.h"), 0o644)
	if err != nil {
		return err
	}
	return b.writeXcodeConfiguration()
}

func unifdef(source string, target string) error {
	command := exec.Command("unifdef", append(slices.Clone(xnuUnifdef), "-o", target, source)...)
	command.Stderr = os.Stderr
	err := command.Run()
	var exitError *exec.ExitError
	if err == nil || errors.As(err, &exitError) && exitError.ExitCode() == 1 {
		return nil
	}
	return E.Cause(err, "unifdef ", source)
}
