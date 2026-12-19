//go:build !darwin || !cgo

package vmbridge

import "errors"

var errUnavailable = errors.New("vmnet bridging requires macOS and cgo")

func Interfaces() ([]Interface, error) { return nil, errUnavailable }

func openNative(string, [16]byte) (linkIO, linkInfo, error) {
	return nil, linkInfo{}, errUnavailable
}
