package artifact

import (
	"crypto/sha1"
	"encoding/hex"
	"os/exec"

	F "github.com/sagernet/sing/common/format"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"
)

type Artifact struct {
	Name   string
	Inputs []string
}

var Binary = Artifact{"binary", []string{
	"Makefile", "cmd/build", "frameworks", "go.mod", "go.sum", "internal/tool", "packages", "root", "sources", "tools",
}}

func (a Artifact) Tag() (string, error) {
	files, err := tool.Output(exec.Command("git", append([]string{"ls-files", "-s", "--"}, a.Inputs...)...))
	if err != nil {
		return "", err
	}
	hash := sha1.New()
	hash.Write([]byte(F.ToString("blob ", len(files), "\x00", files)))
	return a.Name + "." + hex.EncodeToString(hash.Sum(nil))[:12], nil
}
