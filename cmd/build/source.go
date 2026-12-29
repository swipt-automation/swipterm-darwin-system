package main

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	"github.com/swipt-automation/swipterm-darwin-system/internal/tool"

	"golang.org/x/sync/errgroup"
)

const sourceStamp = ".swipterm-stamp"

type source struct {
	name string
	// The path of the submodule that holds the source, which is used as it is checked out.
	submodule  string
	repository string
	revision   string
	// The parts of the repository that are taken, all of it if none.
	paths  []string
	url    string
	sha256 string
}

// forkSource is a source that is changed for the system, in a fork.
func forkSource(name string) source {
	return source{name: name, submodule: "sources/" + name}
}

func appleSource(tag string) source {
	project := tag[:strings.LastIndex(tag, "-")]
	return source{name: tag, repository: "https://github.com/apple-oss-distributions/" + project + ".git", revision: tag}
}

func gitSource(name string, repository string, revision string, paths ...string) source {
	return source{name: name, repository: repository, revision: revision, paths: paths}
}

func archiveSource(name string, url string, sha256 string) source {
	return source{name: name, url: url, sha256: sha256}
}

func (s source) identity() string {
	if s.url != "" {
		return s.url + "#" + s.sha256
	}
	identity := s.repository + "#" + s.revision
	if len(s.paths) > 0 {
		identity += ":" + strings.Join(s.paths, ",")
	}
	return identity
}

func (b *builder) sourcePath(s source) (string, error) {
	if s.submodule != "" {
		return filepath.Join(b.repository, s.submodule), nil
	}
	directory := filepath.Join(b.work, "sources", s.name)
	stamp, _ := os.ReadFile(filepath.Join(directory, sourceStamp))
	if string(stamp) != s.identity() {
		return "", E.New("source ", s.name, " is not fetched")
	}
	return directory, nil
}

func (b *builder) fetchSources() error {
	fetched := make(map[string]bool)
	var submodules []string
	var group errgroup.Group
	group.SetLimit(8)
	for _, s := range b.sources() {
		if fetched[s.name] {
			continue
		}
		fetched[s.name] = true
		if s.submodule != "" {
			submodules = append(submodules, s.submodule)
			continue
		}
		group.Go(func() error {
			err := b.fetchSource(s)
			if err != nil {
				return E.Cause(err, "fetch ", s.name)
			}
			return nil
		})
	}
	group.Go(func() error { return checkoutSubmodules(submodules) })
	return group.Wait()
}

// checkoutSubmodules checks out the submodules that are not checked out yet. One that is keeps its state.
func checkoutSubmodules(paths []string) error {
	missing := common.Filter(paths, func(path string) bool {
		_, err := os.Stat(filepath.Join(path, ".git"))
		return err != nil
	})
	if len(missing) == 0 {
		return nil
	}
	return tool.Run(exec.Command("git", append([]string{"submodule", "update", "--init", "--"}, missing...)...))
}

func (b *builder) fetchSource(s source) error {
	directory := filepath.Join(b.work, "sources", s.name)
	stamp, _ := os.ReadFile(filepath.Join(directory, sourceStamp))
	if string(stamp) == s.identity() {
		return nil
	}
	os.Stderr.WriteString("fetch " + s.identity() + "\n")
	temporary := directory + ".partial"
	err := os.RemoveAll(temporary)
	if err == nil {
		err = os.MkdirAll(temporary, 0o755)
	}
	if err != nil {
		return err
	}
	if s.url != "" {
		err = b.fetchArchive(s, temporary)
	} else {
		err = b.fetchGit(s, temporary)
	}
	if err != nil {
		return err
	}
	err = os.WriteFile(filepath.Join(temporary, sourceStamp), []byte(s.identity()), 0o644)
	if err != nil {
		return err
	}
	err = os.RemoveAll(directory)
	if err != nil {
		return err
	}
	return os.Rename(temporary, directory)
}

func (b *builder) fetchGit(s source, destination string) error {
	repository := filepath.Join(b.work, "git", s.name+".git")
	_, err := os.Stat(repository)
	if err != nil {
		err = tool.Run(exec.Command("git", "init", "--quiet", "--bare", repository))
		if err != nil {
			return err
		}
	}
	ref := s.revision
	if hash, err := hex.DecodeString(ref); err != nil || len(hash) != 20 {
		ref = "refs/tags/" + ref
	}
	err = tool.Run(exec.Command("git", "-C", repository, "fetch", "--quiet", "--depth", "1", s.repository, ref))
	if err != nil {
		return err
	}
	return pipe(exec.Command("git", slices.Concat([]string{"-C", repository, "archive", "--format=tar", "FETCH_HEAD"}, s.paths)...), exec.Command("tar", "-x", "-C", destination))
}

func (b *builder) fetchArchive(s source, destination string) error {
	response, err := http.Get(s.url)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return E.New("unexpected status: ", response.Status)
	}
	name := filepath.Base(s.url)
	file, err := os.Create(filepath.Join(destination, name))
	if err != nil {
		return err
	}
	hash := sha256.New()
	_, err = io.Copy(io.MultiWriter(file, hash), response.Body)
	err = E.Errors(err, file.Close())
	if err != nil {
		return err
	}
	sum := hex.EncodeToString(hash.Sum(nil))
	if sum != s.sha256 {
		return E.New("checksum mismatch: ", sum)
	}
	if !strings.Contains(name, ".tar.") {
		return nil
	}
	err = tool.Run(exec.Command("tar", "-x", "-f", filepath.Join(destination, name), "-C", destination, "--strip-components=1"))
	if err != nil {
		return err
	}
	return os.Remove(filepath.Join(destination, name))
}

func pipe(producer *exec.Cmd, consumer *exec.Cmd) error {
	producer.Stderr = os.Stderr
	consumer.Stderr = os.Stderr
	var err error
	consumer.Stdin, err = producer.StdoutPipe()
	if err != nil {
		return err
	}
	err = producer.Start()
	if err != nil {
		return err
	}
	return E.Errors(consumer.Run(), producer.Wait())
}
