//go:build offline && !external_deps

package embedded

// Variant is the release build this binary is: the offline build embeds every
// image it starts, so it never pulls from a registry.
const Variant = "offline"
