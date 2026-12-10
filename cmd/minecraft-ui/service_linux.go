//go:build linux

package main

import "context"

func runNativeService(context.Context, string, func(context.Context) error) (bool, error) {
	return false, nil
}
