//go:build !offline || external_deps

package embedded

// Variant is the release build this binary is: the online build pulls the
// images it does not embed when it starts. An external-dependency build embeds
// no images, so it is an online build too.
const Variant = "online"
