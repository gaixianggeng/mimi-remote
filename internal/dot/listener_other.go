//go:build !darwin && !linux

package dot

import (
	"errors"
	"net"
)

func privateListener(string) (net.Listener, error) {
	return nil, errors.New("private Dot sockets require macOS or Linux")
}
