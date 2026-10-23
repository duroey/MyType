//go:build darwin || linux

package main

import (
	"errors"
	"os"
	"syscall"
)

// openPrivateFile refuses symlinks when opening a local secret or state file.
func openPrivateFile(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
}

// acquireFileLock holds a nonblocking process lock until the returned file closes.
func acquireFileLock(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
		f.Close()
		return nil, errors.New("state lock must be a regular 0600 file")
	}
	if err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, errors.New("state is locked; stop the gateway before issuing or revoking tokens")
	}
	return f, nil
}
