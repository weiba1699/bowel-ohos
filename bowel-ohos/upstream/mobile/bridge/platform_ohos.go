//go:build ohos

package bridge

// The OHOS build is compiled with GOOS=linux, so runtime.GOOS can't tell it
// apart from a desktop. The build tag does.
const ohosBuild = true

// defaultHostname names the phone on the tailnet when the user hasn't.
const defaultHostname = "bowel-ohos"
