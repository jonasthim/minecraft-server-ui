//go:build !windows

package selfupdate

import "syscall"

// stateReadFlags never blocks on a FIFO swapped in after Lstat. O_NOFOLLOW is
// requested explicitly (os.Root adds it per component and resolves in-root
// links itself); the opened handle is fstat-checked and identity-bound.
const stateReadFlags = syscall.O_RDONLY | syscall.O_NONBLOCK | syscall.O_NOFOLLOW | syscall.O_CLOEXEC
