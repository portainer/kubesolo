// Package detect identifies the host system's architecture, libc variant,
// init system, and environment type. All detection is performed by reading
// the filesystem and /proc directly — no external commands are invoked,
// keeping the installer binary dependency-free.
package detect

import (
	"debug/elf"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
)

// InitSystem represents the process supervision system running on the host.
type InitSystem string

const (
	InitSystemd InitSystem = "systemd"
	InitOpenRC  InitSystem = "openrc"
	InitS6      InitSystem = "s6"
	InitRunit   InitSystem = "runit"
	InitSysV    InitSystem = "sysvinit"
	InitUpstart InitSystem = "upstart"
	InitUnknown InitSystem = "unknown"
)

// Environment represents the type of runtime environment detected on the host.
type Environment string

const (
	EnvContainer Environment = "container"
	EnvEmbedded  Environment = "embedded"
	EnvARM       Environment = "arm"
	EnvStandard  Environment = "standard"
)

// LibC represents the C library variant in use on the host.
type LibC string

const (
	LibCGlibc LibC = "glibc"
	LibCMusl  LibC = "musl"
)

// SystemInfo contains all detected properties of the host system needed by
// the installer to select the correct binary variant and service backend.
type SystemInfo struct {
	OS          string
	Arch        string
	LibC        LibC
	InitSystem  InitSystem
	Environment Environment

	// ArchiveSuffix is the arch component of the release tarball name,
	// e.g. "amd64", "arm64", "arm", "riscv64"
	ArchiveSuffix string

	// LibCSuffix is either "" (glibc build) or "-musl" (musl build, also for
	// a glibc too old for the glibc build), appended after the arch in the
	// release tarball name
	LibCSuffix string
}

// The release builds of KubeSolo. The offline build embeds every image it
// starts; the online build pulls the ones it does not embed.
const (
	VariantOnline  = "online"
	VariantOffline = "offline"
)

// ArchiveName returns the fully-qualified tarball name for the given version
// and variant, e.g. "kubesolo-v1.3.2-linux-amd64.tar.gz" or, for the offline
// build, "kubesolo-v1.3.2-linux-amd64-offline.tar.gz". Any variant but
// VariantOffline names the online build.
func (s *SystemInfo) ArchiveName(version, variant string) string {
	suffix := ""
	if variant == VariantOffline {
		suffix = "-offline"
	}
	return fmt.Sprintf("kubesolo-%s-%s-%s%s%s.tar.gz", version, s.OS, s.ArchiveSuffix, s.LibCSuffix, suffix)
}

// InstallerName returns the release asset name of the kubesoloctl binary for
// this host, e.g. "kubesoloctl-linux-amd64".
// Unlike ArchiveName, the kubesoloctl binary is published as a single asset per
// arch with no libc split — the binary is a pure-Go CGO_ENABLED=0 binary
// that runs on both glibc and musl systems.
func (s *SystemInfo) InstallerName() string {
	return fmt.Sprintf("kubesoloctl-%s-%s", s.OS, s.ArchiveSuffix)
}

// ForTarget constructs a SystemInfo for a specific target architecture without
// probing the current host. Use this when preparing an offline bundle for a
// machine with a different architecture than the one running the installer.
//
// arch must be one of: amd64, arm64, arm, riscv64, or any of those with a
// -musl suffix. The -musl suffix selects the musl libc variant for the KubeSolo
// archive; it does not affect the installer binary asset name, which has no
// libc split (see InstallerName).
// InitSystem and Environment are set to Unknown/Standard — they are not relevant
// for bundle downloads.
func ForTarget(arch string) (*SystemInfo, error) {
	type entry struct {
		archSuffix string
		libcSuffix string
	}
	targets := map[string]entry{
		"amd64":        {"amd64", ""},
		"arm64":        {"arm64", ""},
		"arm":          {"arm", ""},
		"riscv64":      {"riscv64", ""},
		"amd64-musl":   {"amd64", "-musl"},
		"arm64-musl":   {"arm64", "-musl"},
		"arm-musl":     {"arm", "-musl"},
		"riscv64-musl": {"riscv64", "-musl"},
	}
	t, ok := targets[arch]
	if !ok {
		return nil, fmt.Errorf(
			"unsupported target arch %q: valid values are amd64, arm64, arm, riscv64, "+
				"amd64-musl, arm64-musl, arm-musl, riscv64-musl",
			arch,
		)
	}
	return &SystemInfo{
		OS:            "linux",
		Arch:          t.archSuffix,
		ArchiveSuffix: t.archSuffix,
		LibCSuffix:    t.libcSuffix,
		InitSystem:    InitUnknown,
		Environment:   EnvStandard,
	}, nil
}

// Detect collects all relevant system information and returns a populated
// SystemInfo. It returns an error only for unsupported (untargetable) hosts,
// i.e. an architecture with no published KubeSolo build.
func Detect() (*SystemInfo, error) {
	// On macOS, KubeSolo runs as a container — no init system or libc
	// detection is needed, only the host arch matters.
	if runtime.GOOS == "darwin" {
		arch, archSuffix, err := detectArch()
		if err != nil {
			return nil, err
		}
		return &SystemInfo{
			OS:            "darwin",
			Arch:          arch,
			ArchiveSuffix: archSuffix,
			LibC:          "",
			LibCSuffix:    "",
			InitSystem:    InitUnknown,
			Environment:   EnvStandard,
		}, nil
	}

	arch, archSuffix, err := detectArch()
	if err != nil {
		return nil, err
	}

	libc, libcSuffix := detectLibC(glibcBuildNeeds)

	return &SystemInfo{
		OS:            "linux",
		Arch:          arch,
		ArchiveSuffix: archSuffix,
		LibC:          libc,
		LibCSuffix:    libcSuffix,
		InitSystem:    detectInitSystem(),
		Environment:   detectEnvironment(),
	}, nil
}

// detectArch maps the Go runtime architecture to the KubeSolo release naming
// convention. Returns an error for unsupported architectures.
func detectArch() (goArch, archiveSuffix string, err error) {
	goArch = runtime.GOARCH
	switch goArch {
	case "amd64":
		archiveSuffix = "amd64"
	case "arm64":
		archiveSuffix = "arm64"
	case "arm":
		archiveSuffix = "arm"
	case "riscv64":
		archiveSuffix = "riscv64"
	default:
		return "", "", fmt.Errorf("unsupported architecture: %s", goArch)
	}
	return goArch, archiveSuffix, nil
}

// detectLibC determines whether the host uses glibc or musl by probing the
// presence of musl's dynamic linker under /lib and /usr/lib. The installer
// binary itself is pure Go (CGO_ENABLED=0), so it runs on both — but the
// KubeSolo binary it downloads is CGO-linked and requires the correct variant.
// The release matrix builds a musl archive for every supported arch, so this
// never has to reject a host on libc grounds. The musl build is static, so a
// glibc that doesn't define glibcNeeds gets it too.
func detectLibC(glibcNeeds string) (libc LibC, libcSuffix string) {
	muslPatterns := []string{
		"/lib/ld-musl-*.so.1",
		"/usr/lib/ld-musl-*.so.1",
	}
	for _, pattern := range muslPatterns {
		matches, _ := filepath.Glob(pattern)
		if len(matches) > 0 {
			return LibCMusl, "-musl"
		}
	}
	if versions, ok := glibcVersions(); ok && !slices.Contains(versions, glibcNeeds) {
		return LibCGlibc, "-musl"
	}
	return LibCGlibc, ""
}

// glibcBuildNeeds is the newest glibc symbol version the glibc build links
// against. An older glibc, such as RHEL 8's 2.28, refuses to run it.
const glibcBuildNeeds = "GLIBC_2.34"

// glibcVersions returns the symbol versions the host's libc.so.6 defines,
// which the dynamic linker checks before it runs a glibc binary. ok is false
// when no libc.so.6 for this architecture can be read.
func glibcVersions() (versions []string, ok bool) {
	machine, class, known := elfTarget(runtime.GOARCH)
	if !known {
		return nil, false
	}
	return glibcVersionsIn([]string{
		"/lib64/libc.so.6",
		"/usr/lib64/libc.so.6",
		"/lib/libc.so.6",
		"/usr/lib/libc.so.6",
		"/lib/*/libc.so.6",
		"/usr/lib/*/libc.so.6",
	}, machine, class)
}

// glibcVersionsIn reads the first libc.so.6 matching patterns that is built
// for machine and class. A multiarch host can carry a libc for another
// architecture, such as /lib/i386-linux-gnu/libc.so.6 on amd64, and that one
// says nothing about the loader the KubeSolo binary will run under.
func glibcVersionsIn(patterns []string, machine elf.Machine, class elf.Class) (versions []string, ok bool) {
	for _, pattern := range patterns {
		matches, _ := filepath.Glob(pattern)
		for _, path := range matches {
			f, err := elf.Open(path)
			if err != nil {
				continue
			}
			if f.Machine != machine || f.Class != class {
				_ = f.Close()
				continue
			}
			defined, err := f.DynamicVersions()
			_ = f.Close()
			if err != nil {
				continue
			}
			for _, v := range defined {
				versions = append(versions, v.Name)
			}
			return versions, true
		}
	}
	return nil, false
}

// elfTarget returns the ELF machine and class of a libc that goArch binaries
// load. known is false for an architecture KubeSolo doesn't build for.
func elfTarget(goArch string) (machine elf.Machine, class elf.Class, known bool) {
	switch goArch {
	case "amd64":
		return elf.EM_X86_64, elf.ELFCLASS64, true
	case "arm64":
		return elf.EM_AARCH64, elf.ELFCLASS64, true
	case "arm":
		return elf.EM_ARM, elf.ELFCLASS32, true
	case "riscv64":
		return elf.EM_RISCV, elf.ELFCLASS64, true
	}
	return 0, 0, false
}

// detectInitSystem probes the host for a known process supervision system.
// Detection is performed by checking filesystem landmarks and binary presence
// in PATH-equivalent locations — no subprocess execution.
func detectInitSystem() InitSystem {
	// systemd: socket or units directory present and systemctl is reachable
	if fileExists("/run/systemd/private") || (fileExists("/etc/systemd/system") && commandExists("systemctl")) {
		return InitSystemd
	}

	// upstart: sbin/init with --version that mentions "upstart"
	// We check /etc/init as a pragmatic proxy to avoid exec'ing init
	if fileExists("/etc/init") && !fileExists("/etc/systemd") {
		if fileExists("/sbin/initctl") || commandExists("initctl") {
			return InitUpstart
		}
	}

	// OpenRC: openrc binary or /sbin/openrc
	if commandExists("openrc") || fileExists("/sbin/openrc") {
		return InitOpenRC
	}

	// s6: supervision tree directory or s6-svc binary
	if fileExists("/etc/s6") || commandExists("s6-svc") || fileExists("/etc/s6-overlay") {
		return InitS6
	}

	// runit: service directory or runit binary
	if commandExists("runit") || fileExists("/etc/runit") || fileExists("/var/service") {
		return InitRunit
	}

	// SysV: /etc/init.d directory (broad fallback that covers many distros)
	if fileExists("/etc/init.d") {
		return InitSysV
	}

	return InitUnknown
}

// detectEnvironment classifies the runtime context as container, embedded,
// ARM single-board, or standard server/VM.
func detectEnvironment() Environment {
	// Container: Docker or Podman markers
	if fileExists("/.dockerenv") || fileExists("/run/.containerenv") {
		return EnvContainer
	}

	// Check cgroup v1 for docker identity
	if data, err := os.ReadFile("/proc/1/cgroup"); err == nil {
		if strings.Contains(string(data), "docker") {
			return EnvContainer
		}
	}

	// Embedded single-board computers: Raspberry Pi, BeagleBoard, ODROID etc.
	if data, err := os.ReadFile("/proc/device-tree/model"); err == nil {
		model := strings.ToLower(string(data))
		for _, marker := range []string{"raspberry", "beagle", "odroid", "nano", "rock"} {
			if strings.Contains(model, marker) {
				return EnvEmbedded
			}
		}
	}

	// ARM architecture without a recognised board marker
	if runtime.GOARCH == "arm" || runtime.GOARCH == "arm64" {
		return EnvARM
	}

	return EnvStandard
}

// fileExists reports whether path exists on the filesystem (file or directory).
func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// commandExists reports whether a binary named cmd can be found in the standard
// system binary directories. This mirrors `command -v` without exec'ing a shell.
func commandExists(cmd string) bool {
	searchPaths := []string{
		"/usr/local/sbin", "/usr/local/bin",
		"/usr/sbin", "/usr/bin",
		"/sbin", "/bin",
	}
	for _, dir := range searchPaths {
		if _, err := os.Stat(filepath.Join(dir, cmd)); err == nil {
			return true
		}
	}
	return false
}
