//go:build windows

package selfupdate

import "os"

// Windows has no FIFO special files in the filesystem namespace; os.Root
// already refuses reparse escapes. The opened handle is still fstat-checked.
const stateReadFlags = os.O_RDONLY
