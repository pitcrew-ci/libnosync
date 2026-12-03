// SPDX-License-Identifier: Apache-2.0

// Command gospawn creates the file that is its first argument, calls
// Sync, and then starts /bin/sh with exec.Command. It prints "child ok"
// or the error. Run it with the library inserted. The test checks that
// the environment of the child holds no library entry.
package main

import (
	"fmt"
	"os"
	"os/exec"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: gospawn FILE")
		os.Exit(2)
	}
	f, err := os.Create(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if _, err := f.Write([]byte{'x'}); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := f.Sync(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	f.Close()
	if err := exec.Command("/bin/sh", "-c", "exit 0").Run(); err != nil {
		fmt.Println("child failed:", err)
		os.Exit(1)
	}
	fmt.Println("child ok")
}
