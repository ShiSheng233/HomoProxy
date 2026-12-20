package worker

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

const tailscaleRoot = "/Library/Application Support/dev.shisheng.homoproxy.ts"

// Neither the tag nor the control URL is a path component. Keep state
// separate across accounts on different control servers using the same tag.
func tailscalePaths(tag, controlURL string) (string, string) {
	id := sha256.Sum256([]byte(tag + "\x00" + controlURL))
	key := hex.EncodeToString(id[:])
	return filepath.Join(tailscaleRoot, "state", key), filepath.Join(tailscaleRoot, "state", key+"-inbox")
}

// The root daemon provisions only the parent directories. A subscription
// check never calls this function. sing-box creates the two private leaves
// during Start, after validation and only with the worker's credentials.
func tailscaleDirectories(tag, controlURL string) (string, string, error) {
	state, inbox := tailscalePaths(tag, controlURL)
	if !privateDirectory(tailscaleRoot, 0, 0711, false) ||
		!privateDirectory(filepath.Dir(state), nobody, 0700, false) ||
		!privateDirectory(state, nobody, 0700, true) ||
		!privateDirectory(inbox, nobody, 0700, true) {
		return "", "", errors.New("invalid Tailscale state directory")
	}
	return state, inbox, nil
}

func privateDirectory(path string, owner uint32, mode os.FileMode, allowMissing bool) bool {
	info, err := os.Lstat(path)
	if err != nil {
		return allowMissing && errors.Is(err, os.ErrNotExist)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == owner && info.IsDir() && info.Mode().Perm() == mode
}
